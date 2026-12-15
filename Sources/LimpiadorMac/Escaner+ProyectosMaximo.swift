import Darwin
import Foundation

extension Escaner {
    static let esperaProyecto: TimeInterval = 2 * 3600

    private static func directorioProyecto(_ ruta: String) -> Bool {
        var st = stat()
        return lstat(ruta, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR && st.st_uid == getuid()
    }

    /// Nunca aceptar un marcador vacío, remoto o enlazado. El ctime también detecta
    /// sustituciones que conservan el mtime después de preparar la lista.
    private static func marcador(_ ruta: String, hasta: Date? = nil, admiteVacio: Bool = false) -> Bool {
        var st = stat()
        guard lstat(ruta, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_flags & UInt32(SF_DATALESS) == 0, admiteVacio || st.st_size > 0 else { return false }
        guard let hasta else { return true }
        return Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1e9 <= hasta.timeIntervalSince1970
    }

    private static func archivoBloqueo(_ modulos: String, raiz: String, hasta: Date?) -> String? {
        var padre = Rutas.padre(modulos)
        guard directorioProyecto(modulos), marcador(padre + "/package.json", hasta: hasta) else { return nil }
        let nombres = ["bun.lock", "bun.lockb", "package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml"]
        while padre == raiz || padre.hasPrefix(raiz + "/") {
            for nombre in nombres where Rutas.existe(padre + "/" + nombre) {
                let ruta = padre + "/" + nombre
                return marcador(ruta, hasta: hasta) ? ruta : nil
            }
            if padre == raiz { break }
            padre = Rutas.padre(padre)
        }
        return nil
    }

    static func bloqueoNode(_ modulos: String, raiz: String, hasta: Date? = nil) -> Bool {
        archivoBloqueo(modulos, raiz: raiz, hasta: hasta) != nil
    }

    private static func metadatosNode(_ ruta: String) -> [String: Any]? {
        guard marcador(ruta) else { return nil }
        let fd = open(ruta, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let archivo = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? archivo.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= 16_000_000,
              let datos = try? archivo.read(upToCount: Int(st.st_size)), datos.count == Int(st.st_size) else { return nil }
        return (try? JSONSerialization.jsonObject(with: datos, options: [.json5Allowed])) as? [String: Any]
    }

    /// El fichero transitorio de configuración de Vite suele dejar una carpeta
    /// vacía con mtime de hoy. No se borra ni se usa su fecha para los paquetes.
    /// Los documentos sueltos y los enlaces a paquetes de trabajo se quedan.
    static func partesNode(_ modulos: URL, raiz: String? = nil) -> (caches: [URL], dependencias: [URL]) {
        guard directorioProyecto(modulos.path) else { return ([], []) }
        let padre = Rutas.padre(modulos.path)
        let bloqueo = archivoBloqueo(modulos.path, raiz: raiz ?? padre, hasta: nil)
        let tipo = bloqueo.map { Rutas.nombre($0) } ?? ""
        let versiones = ["bun.lock", "package-lock.json", "npm-shrinkwrap.json"].contains(tipo)
            ? bloqueo.flatMap { metadatosNode($0)?["packages"] as? [String: Any] } : nil
        let manifiesto = metadatosNode(padre + "/package.json")
        func paquete(_ u: URL) -> Bool {
            let nombre = String(u.path.dropFirst(modulos.path.count + 1))
            guard manifiesto != nil, directorioProyecto(u.path),
                  let datos = metadatosNode(u.path + "/package.json"),
                  datos["name"] as? String == nombre, let version = datos["version"] as? String,
                  version.first?.isNumber == true else { return false }
            // Las transitivas también deben figurar en el bloqueo. Se conservan
            // los paquetes locales, aliases, versiones distintas y workspaces.
            if tipo == "bun.lock" {
                let entrada = versiones?[nombre] as? [Any]
                return entrada?.first as? String == nombre + "@" + version
            }
            if tipo == "package-lock.json" || tipo == "npm-shrinkwrap.json" {
                let entrada = versiones?["node_modules/" + nombre] as? [String: Any]
                return entrada?["version"] as? String == version && entrada?["integrity"] is String
            }
            // Para otros formatos, solo dependencias directas de registro.
            return ["dependencies", "devDependencies", "optionalDependencies"].contains { campo in
                guard let declaradas = manifiesto?[campo] as? [String: String], let rango = declaradas[nombre] else { return false }
                return rango == version || rango == "^" + version || rango == "~" + version
            }
        }
        var caches = [URL](), dependencias = [URL]()
        var bin: URL?
        for u in Rutas.hijos(modulos) {
            let nombre = u.lastPathComponent
            if nombre == ".vite" || nombre == ".cache" {
                if directorioProyecto(u.path) { caches.append(u) }
            } else if nombre == ".bin", directorioProyecto(u.path) {
                // Los lanzadores habituales son enlaces. No incluir scripts propios.
                let entradas = Rutas.hijos(u)
                if !entradas.isEmpty && entradas.allSatisfy({ hijo in
                    var st = stat()
                    return lstat(hijo.path, &st) == 0 && st.st_mode & S_IFMT == S_IFLNK
                }) { bin = u }
            } else if nombre.hasPrefix("@"), directorioProyecto(u.path) {
                let paquetes = Rutas.hijos(u)
                if !paquetes.isEmpty && paquetes.allSatisfy(paquete) { dependencias.append(u) }
            } else if !nombre.hasPrefix("."), paquete(u) {
                dependencias.append(u)
            }
        }
        if let bin, !dependencias.isEmpty { dependencias.append(bin) }
        return (caches, dependencias)
    }

    /// En OpenBot los binarios que instala Electron se actualizan por separado.
    /// Mantener la espera completa de cada paquete y de cada ámbito @grupo.
    /// La vigilancia de procesos sigue abarcando el proyecto entero.
    static func gruposNode(_ rutas: [URL], modulos: String, raiz: String, indice: Indice,
                           ahora: Date = Date()) -> [[URL]] {
        let hasta = ahora.addingTimeInterval(-esperaProyecto)
        guard !modulos.isEmpty, modulos == raiz + "/node_modules",
              Rutas.nombre(raiz).lowercased().hasPrefix("openbot"),
              rutas.allSatisfy({ Rutas.padre($0.path) == modulos }),
              bloqueoNode(modulos, raiz: raiz, hasta: hasta) else { return [rutas] }
        let limite = Int(hasta.timeIntervalSince1970)
        var estables = [URL](), recientes = [URL]()
        for u in rutas {
            let t = indice.info(u.path)?.masReciente ?? Fechas.ultimoCambio([u.path], despuesDe: limite)
            if t > 0 && t <= limite { estables.append(u) }
            else { recientes.append(u) }
        }
        guard !recientes.isEmpty else { return [rutas] }
        // Los lanzadores son comunes a ambos grupos. No retirarlos por separado.
        recientes += estables.filter { $0.lastPathComponent == ".bin" }
        estables.removeAll { $0.lastPathComponent == ".bin" }
        return [estables, recientes].filter { !$0.isEmpty }
    }

    /// Extraer lotes por paquete solo dentro de perfiles que Cargo ya haya
    /// generado. El candado persistente no indica por sí solo que esté libre.
    /// El elemento mantiene la vigilancia de todo el proyecto.
    private static func esIntermedioCargo(_ carpeta: String) -> Bool {
        guard ["build", "incremental"].contains(Rutas.nombre(carpeta)) else { return false }
        let perfil = Rutas.padre(carpeta)
        return ["debug", "release"].contains(Rutas.nombre(perfil)) && Rutas.nombre(Rutas.padre(perfil)) == "target"
    }

    private static func perfilCargo(_ carpeta: String, hasta: Date? = nil) -> Bool {
        let perfil = Rutas.padre(carpeta), target = Rutas.padre(perfil)
        guard directorioProyecto(target), directorioProyecto(perfil), directorioProyecto(carpeta),
              marcador(Rutas.padre(target) + "/Cargo.toml", hasta: hasta),
              marcador(perfil + "/.cargo-lock", hasta: hasta, admiteVacio: true)
        else { return false }
        return marcador(target + "/.rustc_info.json", hasta: hasta) || marcador(target + "/CACHEDIR.TAG", hasta: hasta)
    }

    private static func paqueteCargo(_ u: URL, incremental: Bool) -> Bool {
        guard directorioProyecto(u.path), !u.lastPathComponent.hasPrefix(".") else { return false }
        func hash(_ s: String) -> Bool { s.utf8.count == 16 && s.allSatisfy(\.isHexDigit) }
        let nombre = u.lastPathComponent
        if let guion = nombre.lastIndex(of: "-"), guion != nombre.startIndex {
            let sufijo = String(nombre[nombre.index(after: guion)...])
            if incremental {
                return sufijo.utf8.count == 13 && sufijo.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
            }
            if hash(sufijo) { return true }  // Cargo con build/<paquete>-<hash>
        }
        // Cargo con build/<paquete>/<hash>.
        guard !incremental else { return false }
        let versiones = Rutas.hijos(u)
        return !versiones.isEmpty && versiones.allSatisfy { hash($0.lastPathComponent) && directorioProyecto($0.path) }
    }

    /// Mantiene las dos horas completas para cada paquete. Una escritura en un
    /// crate o en Vite no pospone todos los demás. Nunca se ofrecen a la vez
    /// la carpeta completa y sus hijos. Los casos ambiguos quedan fuera.
    static func intermediosPorActividad(_ rutas: [URL], indice: Indice, ahora: Date = Date())
        -> (otros: [URL], rust: [URL], recientes: [URL]) {
        var otros = [URL](), rust = [URL](), recientes = [URL]()
        let limite = Int(ahora.addingTimeInterval(-esperaProyecto).timeIntervalSince1970)
        func quieta(_ u: URL) -> Bool {
            let t = indice.info(u.path)?.masReciente ?? Fechas.ultimoCambio([u.path], despuesDe: limite)
            return t > 0 && t <= limite
        }
        for u in rutas {
            guard esIntermedioCargo(u.path) else {
                otros.append(u)
                continue
            }
            // Incluso si toda la carpeta lleva días en reposo, una entrada suelta
            // sin la estructura de Cargo no se considera regenerable.
            guard perfilCargo(u.path) else { continue }
            let incremental = u.lastPathComponent == "incremental"
            for hijo in Rutas.hijos(u) where !Evaluador.pareceRespaldo(hijo.path)
                && !indice.conEntradasProtegidas.contains(hijo.path) && paqueteCargo(hijo, incremental: incremental) {
                if quieta(hijo) { rust.append(hijo) }
                else { recientes.append(hijo) }
            }
        }
        return (otros, rust, recientes)
    }

    /// La autorización del análisis caduca si desaparece o se reemplaza un
    /// manifiesto, el archivo de bloqueo o un marcador del perfil de Cargo.
    static func conservaRequisitosProyecto(_ el: Elemento) -> Bool {
        guard el.categoria == .proyectos, el.accion == .borrar, el.marcable,
              case .proyecto(_, let raiz) = el.enUso else { return true }
        var modulos = Set<String>(), carpetasCargo = Set<String>()
        for u in el.rutas {
            let padre = Rutas.padre(u.path)
            if Rutas.nombre(padre) == "node_modules" && ![".cache", ".vite"].contains(u.lastPathComponent) {
                modulos.insert(padre)
            }
            if esIntermedioCargo(u.path) { return false } // Nunca retirar un perfil entero.
            if esIntermedioCargo(padre) {
                carpetasCargo.insert(padre)
            }
        }
        for ruta in modulos {
            guard bloqueoNode(ruta, raiz: raiz, hasta: el.creadoParaAnalisis) else { return false }
            let actuales = Set(partesNode(URL(fileURLWithPath: ruta), raiz: raiz).dependencias.map(\.path))
            for u in el.rutas where Rutas.padre(u.path) == ruta && ![".cache", ".vite"].contains(u.lastPathComponent) {
                guard actuales.contains(u.path) else { return false }
            }
        }
        return carpetasCargo.allSatisfy { perfilCargo($0, hasta: el.creadoParaAnalisis) }
    }

    func anotarEsperaProyecto(_ el: Elemento, titulo: String, raiz: String, _ c: Contexto) {
        guard let cambio = el.cambioAnalizado, !el.seleccionado, el.riesgo == .seguro,
              c.procesos.fiable, c.procesos.quienUsa(el) == nil,
              !el.rutas.contains(where: { c.indice.conEntradasProtegidas.contains($0.path) }) else { return }
        let bytes = el.tamanosRutas.reduce(0, +)
        guard bytes >= minimo else { return }
        // Redondear hacia arriba para no sugerir el análisis unos segundos antes del umbral.
        let desde = Date(timeIntervalSince1970: ceil(cambio.addingTimeInterval(Self.esperaProyecto).timeIntervalSince1970 / 60) * 60)
        guard desde > Date() else { return }
        let hora = desde.formatted(date: .abbreviated, time: .shortened)
        c.indice.notas.append(NotaGrande(categoria: .proyectos, titulo: "En espera · " + titulo,
            texto: "Si el proyecto sigue sin uso, vuelve a analizar a partir del \(hora). El tamaño de estas carpetas puede incluir bloques compartidos.",
            ruta: raiz, bytes: bytes))
    }
}
