import Foundation
import Darwin

/// Una referencia a bloques que solo se liberan si desaparecen todas sus rutas.
/// Un inodo con dos enlaces cuenta como un solo clon, pero exige las dos rutas.
/// El identificador de clon y el inodo solo son únicos dentro de su volumen.
struct ReferenciaAPFS {
    let ruta: String
    let dispositivo: Int32
    let inodo: UInt64
    let enlaces: UInt16
    let clon: UInt64
    let copias: UInt32
    let bytes: Int64

    fileprivate struct Clave: Hashable {
        let dispositivo: Int32
        let clon: UInt64
        let inodo: UInt64
    }

    // clon == 0 se reserva para la parte privada de un archivo con varios enlaces.
    fileprivate var clave: Clave {
        Clave(dispositivo: dispositivo, clon: clon, inodo: clon == 0 ? inodo : 0)
    }

    /// El índice reparte el tamaño de un inodo entre sus enlaces. Se descuenta la
    /// parte sin confirmar y se anota qué rutas harían recuperable el resto.
    static func medir(_ st: stat, ruta: @autoclosure () -> String, info: Privado.Info?,
                      referencias: inout [ReferenciaAPFS]) -> Int64 {
        let asignado = Int64(st.st_blocks) * 512
        let enlaces = max(st.st_nlink, 1)
        let parte = asignado / Int64(enlaces)
        guard let info, st.st_flags & UInt32(UF_COMPRESSED) == 0 else { return parte }
        let privado = max(0, min(asignado, info.privado))
        if enlaces > 1 && privado > 0 {
            referencias.append(Self(ruta: ruta(), dispositivo: st.st_dev, inodo: st.st_ino,
                                    enlaces: enlaces, clon: 0, copias: 1, bytes: privado))
        }
        if info.copias >= 2 && info.clon != 0 && asignado > privado {
            referencias.append(Self(ruta: ruta(), dispositivo: st.st_dev, inodo: st.st_ino,
                                    enlaces: enlaces, clon: info.clon, copias: info.copias,
                                    bytes: asignado - privado))
        }
        return enlaces > 1 ? parte : asignado - privado
    }
}

/// Solo se indexan grupos completos. Si queda alguna referencia fuera del recorrido,
/// los bytes ya descontados de la carpeta no se pueden volver a sumar.
struct GruposAPFS {
    /// Hijos que el escáner puede ofrecer en vez de medir la raíz completa.
    static func esFraccionDeArtefacto(_ ruta: String) -> Bool {
        let padre = Rutas.padre(ruta)
        if padre.hasSuffix("/node_modules") { return true }
        return (padre.hasSuffix("/incremental") || padre.hasSuffix("/build"))
            && Rutas.padre(Rutas.padre(padre)).hasSuffix("/target")
    }

    private struct Miembro {
        let ruta: String
        let grupo: Int
    }
    private struct Grupo {
        let cantidad: Int
        let bytes: Int64
        let descontado: Int64
    }
    private var miembros: [Miembro] = []
    private var grupos: [Grupo] = []

    init(_ referencias: [ReferenciaAPFS] = []) {
        let porIdentidad = Dictionary(grouping: referencias, by: \.clave)
        for lote in porIdentidad.values {
            guard let primero = lote.first, primero.bytes > 0,
                  primero.clon == 0 ? primero.copias == 1 && primero.enlaces > 1 : primero.copias >= 2,
                  lote.count >= Int(primero.copias),
                  lote.allSatisfy({ $0.copias == primero.copias && $0.enlaces > 0 && $0.bytes == primero.bytes })
            else { continue }
            let inodos = Dictionary(grouping: lote, by: \.inodo)
            guard inodos.count == Int(primero.copias), Set(lote.map(\.ruta)).count == lote.count,
                  inodos.values.allSatisfy({ nombres in nombres.allSatisfy { Int($0.enlaces) == nombres.count } })
            else { continue }

            for parte in lote { miembros.append(Miembro(ruta: parte.ruta, grupo: grupos.count)) }
            grupos.append(Grupo(cantidad: lote.count, bytes: primero.bytes,
                                descontado: primero.bytes * Int64(primero.copias)))
        }
        miembros.sort { $0.ruta.utf8.lexicographicallyPrecedes($1.ruta.utf8) }
    }

    /// Buscar por prefijo de componentes, no por coincidencia textual de nombres.
    /// "cache" y "cache.old" pueden quedar intercaladas entre "cache" y "cache/".
    private func inicio(_ ruta: String) -> Int {
        var bajo = 0, alto = miembros.count
        while bajo < alto {
            let mitad = (bajo + alto) / 2
            if miembros[mitad].ruta.utf8.lexicographicallyPrecedes(ruta.utf8) { bajo = mitad + 1 }
            else { alto = mitad }
        }
        return bajo
    }

    private func recorrer(_ rutas: [String], _ anotar: (Int, Int) -> Void) {
        guard !miembros.isEmpty else { return }
        let conjunto = Set(rutas)
        var vistas = Set<String>()
        for (i, ruta) in rutas.enumerated() where vistas.insert(ruta).inserted && !Totales.dentroDe(ruta, conjunto) {
            var j = inicio(ruta)
            while j < miembros.count && miembros[j].ruta == ruta {
                anotar(i, j)
                j += 1
            }
            let prefijo = ruta + "/"
            j = inicio(prefijo)
            while j < miembros.count && miembros[j].ruta.utf8.starts(with: prefijo.utf8) {
                anotar(i, j)
                j += 1
            }
        }
    }

    /// Lee las referencias ya indexadas. La primera raíz es la caché de Bun.
    /// Solo sirven grupos completos que también tengan una instalación local.
    func clonesDeBun(_ raices: [String]) -> [(rutas: [String], bytes: Int64)] {
        guard raices.count > 1 else { return [] }
        var partes: [Int: [String]] = [:]
        recorrer(raices) { indice, j in
            let m = miembros[j]
            if indice == 0 {
                guard grupos[m.grupo].bytes >= 8192 || m.ruta.contains("_patch_hash=") else { return }
                partes[m.grupo, default: []].append(m.ruta)
            } else {
                partes[m.grupo]?.append(m.ruta)
            }
        }
        let prefijo = raices[0] + "/"
        return partes.compactMap { g, rutas in
            guard rutas.count == grupos[g].cantidad, let ultima = rutas.last, !ultima.hasPrefix(prefijo) else { return nil }
            return (rutas, grupos[g].bytes)
        }.sorted { $0.bytes == $1.bytes ? $0.rutas[0] < $1.rutas[0] : $0.bytes > $1.bytes }
    }

    /// Restituye una sola vez los bloques compartidos íntegramente dentro del elemento.
    /// Los enlaces pueden repartir el crédito entre varias carpetas de poco tamaño.
    func credito(_ rutas: [String], retenidos: [Int64]) -> (porRuta: [Int64], cubierto: Int64) {
        var coincidencias: [Int: [Int]] = [:]
        recorrer(rutas) { i, j in coincidencias[miembros[j].grupo, default: []].append(i) }
        var extra = [Int64](repeating: 0, count: rutas.count)
        var cubierto: Int64 = 0
        for (g, indices) in coincidencias where indices.count == grupos[g].cantidad {
            var pendiente = grupos[g].bytes
            for i in indices where pendiente > 0 {
                let parte = min(pendiente, retenidos[i] - extra[i])
                extra[i] += parte
                pendiente -= parte
            }
            cubierto += grupos[g].descontado - pendiente
        }
        return (extra, cubierto)
    }

    /// Se hace una vez en el hilo del escáner. Miles de archivos compartidos entre
    /// el mismo par de raíces, como Bun y node_modules, se reducen a una sola regla.
    func plan(_ elementos: [Elemento]) -> PlanAPFS {
        var plan = PlanAPFS()
        guard !miembros.isEmpty else { return plan }
        var opciones = [[Int]](repeating: [], count: miembros.count)
        for el in elementos where el.accion == .borrar && el.tamanoFijo == nil {
            guard plan.indices[el.id] == nil else { continue }
            let indice = plan.indices.count
            plan.indices[el.id] = (indice, el.rutas)
            recorrer(el.rutas.map(\.path)) { _, j in opciones[j].append(indice) }
        }
        var porGrupo = [[[Int]]](repeating: [], count: grupos.count)
        for (j, opcionesRuta) in opciones.enumerated() where !opcionesRuta.isEmpty {
            porGrupo[miembros[j].grupo].append(opcionesRuta)
        }
        for (g, partes) in porGrupo.enumerated() where partes.count == grupos[g].cantidad {
            // Si todas las rutas siempre se deciden juntas, ya figuran en el crédito individual.
            guard let primera = partes.first, partes.contains(where: { $0 != primera }) else { continue }
            let regla = Array(Set(partes)).sorted { $0.lexicographicallyPrecedes($1) }
            plan.reglas[regla, default: 0] += grupos[g].bytes
        }
        return plan
    }
}

struct PlanAPFS {
    fileprivate var indices: [UUID: (indice: Int, rutas: [URL])] = [:]
    fileprivate var reglas: [[[Int]]: Int64] = [:]

    /// Solo el ahorro que exige varias decisiones independientes. Cada fila de una
    /// regla enumera alternativas para cubrir la misma ruta (p. ej., carpeta o hijo).
    private func elegidos(_ elementos: [Elemento]) -> Set<Int> {
        Set(elementos.compactMap { el -> Int? in
            guard el.accion == .borrar, el.tamanoFijo == nil, el.riesgo == .seguro, el.marcable,
                  !el.desmarcadoAMano, !el.vaSiempreALaPapelera else { return nil }
            guard let registro = indices[el.id], registro.rutas == el.rutas else { return nil }
            if CacheElectronAPFS.esCache(el) && !CacheElectronAPFS.tienePareja(el, en: elementos) { return nil }
            return registro.indice
        })
    }

    private func ahorro(_ activos: Set<Int>, atribuir: Bool) -> (total: Int64, porIndice: [Int: Int64]) {
        guard activos.count > 1 else { return (0, [:]) }
        var suma: Int64 = 0
        var porIndice: [Int: Int64] = [:]
        for (regla, bytes) in reglas {
            guard regla.allSatisfy({ $0.contains(where: activos.contains) }),
                  let primera = regla.first else { continue }
            // Si un mismo elemento seleccionado cubre todo, su porRuta ya lo incluye.
            if primera.contains(where: { i in activos.contains(i) && regla.allSatisfy { $0.contains(i) } }) { continue }
            suma += bytes
            if atribuir {
                var necesarios = Set<Int>()
                for opciones in regla {
                    let presentes = opciones.filter(activos.contains)
                    if presentes.count == 1 { necesarios.insert(presentes[0]) }
                }
                for i in necesarios { porIndice[i, default: 0] += bytes }
            }
        }
        return (suma, porIndice)
    }

    func adicional(_ elementos: [Elemento]) -> Int64 {
        guard !reglas.isEmpty else { return 0 }
        return ahorro(elegidos(elementos), atribuir: false).total
    }

    /// Al caer una opción puede desaparecer también el ahorro de su pareja.
    /// Iterar hasta que todos los condicionales sigan aportando al menos 1 MB.
    func sinAhorroConjunto(_ elementos: [Elemento]) -> Set<UUID> {
        var pendientes = Set(elementos.lazy.filter(\.soloEnConjuntoAPFS).map(\.id))
        guard !pendientes.isEmpty else { return [] }
        var activos = elegidos(elementos)
        var fuera = Set<UUID>()
        while !pendientes.isEmpty {
            let margen = ahorro(activos, atribuir: true).porIndice
            let quitar = pendientes.filter { id in
                guard let i = indices[id]?.indice else { return true }
                return margen[i, default: 0] < 1_000_000
            }
            guard !quitar.isEmpty else { break }
            for id in quitar {
                if let i = indices[id]?.indice { activos.remove(i) }
            }
            fuera.formUnion(quitar)
            pendientes.subtract(quitar)
        }
        return fuera
    }
}

/// Algunas herramientas de desarrollo clonan la distribución de Electron desde
/// ~/Library/Caches/<herramienta>/electron-dist/<versión> a node_modules.
/// Reservamos el padre entero, incluso si el formato es desconocido o ya está en uso.
/// Solo el directorio de una versión comprobada puede entrar en el lote conjunto.
enum CacheElectronAPFS {
    private static let ejecutable = "dist/Electron.app/Contents/MacOS/Electron"

    static func reservada(_ carpeta: URL) -> Bool {
        var st = stat()
        return lstat(carpeta.path + "/electron-dist", &st) == 0
    }

    static func esCache(_ el: Elemento) -> Bool {
        el.categoria == .cachesApps && el.rutas.count == 1
            && el.rutas[0].deletingLastPathComponent().lastPathComponent == "electron-dist"
    }

    /// Cuando ya no existe un clon instalado, no exigir retirar node_modules.
    /// ProgramaMaximo comprueba que sea una versión oficial de la caché local,
    /// su manifiesto completo, la firma y que el ejecutable tenga bloques propios.
    private static func independiente(_ version: URL, procesos p: Procesos) -> Elemento? {
        let base = ProgramaMaximo.cache
        guard version.deletingLastPathComponent().path == base.path, p.fiable, p.abiertos.leidos,
              p.appAbierta(["OpenBot", "com.github.Electron"]) == nil,
              p.usando(base.path) == nil,
              !p.lineas.contains(where: { $0.contains("openbot") && ($0.contains("electron") || $0.contains("install")) }),
              ProgramaMaximo.electron(version: version.path, proyectos: []) != nil,
              let cambio = Fechas.masRecienteDentro(version, maximo: 10_000) else { return nil }
        return Elemento(nombre: CachesMaximo200.electron,
            detalle: "Distribución local de Electron \(version.lastPathComponent) sin compartir el ejecutable con una instalación.",
            consecuencia: "La próxima instalación de OpenBot podría descargar Electron otra vez. Se conservan los paquetes de tus proyectos.",
            rutas: [version], ultimoUso: cambio, categoria: .cachesApps, riesgo: .seguro, seleccionado: true,
            motivos: [.bien("checkmark.shield", "Distribución verificada", "Se verificaron el inventario, las firmas y las huellas SHA-256 de la distribución.")],
            enUso: .rutas(nombre: "Electron de OpenBot", raiz: base.path), dueno: "OpenBot",
            nivel: .maximo, costes: [.descarga(bytes: 0)], cambioAnalizado: cambio)
    }

    static func independientes(_ carpeta: URL, procesos: Procesos) -> [Elemento] {
        guard carpeta.path == ProgramaMaximo.cache.deletingLastPathComponent().path,
              CachesMaximo200.directorio(ProgramaMaximo.cache) else { return [] }
        return Rutas.hijos(ProgramaMaximo.cache).compactMap { independiente($0, procesos: procesos) }
    }

    static func candidatas(_ carpeta: URL, artefactos: [Artefacto]) -> [Elemento] {
        let raiz = carpeta.appendingPathComponent("electron-dist", isDirectory: true)
        guard carpeta.deletingLastPathComponent().path == Rutas.enHome("Library/Caches").path,
              Rutas.real(raiz) == raiz.path else { return [] }
        let modulos = artefactos.filter { $0.tipo == .node && $0.ruta.hasSuffix("/node_modules") }
        guard !modulos.isEmpty else { return [] }
        return Rutas.hijos(raiz).compactMap { version in
            let binario = version.appendingPathComponent(ejecutable)
            guard Rutas.real(binario) == binario.path, let info = Privado.consultar(binario.path),
                  info.clon != 0, info.copias == 2, info.privado == 0,
                  let nodo = modulos.first(where: { a in
                      let otro = URL(fileURLWithPath: a.ruta + "/electron/" + ejecutable)
                      var s = stat(), t = stat()
                      guard lstat(otro.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG,
                            lstat(binario.path, &t) == 0, t.st_dev == s.st_dev, s.st_ino != t.st_ino,
                            Rutas.real(otro) == otro.path, let par = Privado.consultar(otro.path) else { return false }
                      return par.clon == info.clon && par.copias == 2 && par.privado == 0
                  }) else { return nil }
            let proyecto = Rutas.padre(nodo.ruta)
            let copia = URL(fileURLWithPath: nodo.ruta + "/electron/dist", isDirectory: true)
            guard Escaner.bloqueoNode(nodo.ruta, raiz: proyecto),
                  let cambio = comprobar(version, copia: copia) else { return nil }
            let nombre = carpeta.lastPathComponent
            return Elemento(
                nombre: "Caché de Electron de \(nombre)",
                detalle: "Distribución \(version.lastPathComponent) compartida con las dependencias de \(Rutas.nombre(proyecto)).",
                consecuencia: "Electron se descargará al reinstalar las dependencias. Se conserva el resto de la caché de \(nombre).",
                rutas: [version], ultimoUso: cambio, categoria: .cachesApps, riesgo: .seguro, seleccionado: true,
                motivos: [.bien("checkmark.shield", "Distribución verificada", "Comprobé el inventario y las huellas SHA-256 de la distribución.")],
                enUso: .proyecto(nombre: Rutas.nombre(proyecto), raiz: proyecto), dueno: nombre,
                nivel: .maximo, costes: [.descarga(bytes: 0)], cambioAnalizado: cambio, soloEnConjuntoAPFS: true)
        }
    }

    /// Exige el elemento concreto de dependencias. Otra caché elegida para un
    /// proyecto diferente no justifica retirar esta versión.
    static func tienePareja(_ el: Elemento, en lote: [Elemento], exitosos: Set<UUID>? = nil) -> Bool {
        guard case .proyecto(_, let proyecto) = el.enUso else { return false }
        let modulos = proyecto + "/node_modules"
        return lote.contains { otro in
            guard otro.categoria == .proyectos, otro.accion == .borrar, otro.marcable, !otro.desmarcadoAMano,
                  !otro.vaSiempreALaPapelera, otro.tamanoFijo == nil, otro.cambioAnalizado != nil,
                  case .proyecto(_, let raiz) = otro.enUso, raiz == proyecto,
                  exitosos?.contains(otro.id) != false else { return false }
            return otro.rutas.contains { $0.path == modulos + "/electron" }
        }
    }

    /// La comprobación del manifiesto se repite después de retirar la dependencia.
    /// Una selección manual, una retirada parcial o una reinstalación no son suficientes.
    static func permiteRetirar(_ el: Elemento, maximo: Bool, lote: [Elemento], exitosos: Set<UUID>,
                               procesos: Procesos? = nil) -> Bool {
        guard esCache(el) else { return true }
        if el.nombre == CachesMaximo200.electron {
            guard maximo, el.accion == .borrar, !el.soloEnConjuntoAPFS, el.marcable, !el.desmarcadoAMano,
                  el.riesgo == .seguro, el.nivel == .maximo, let procesos,
                  let actual = independiente(el.rutaPrincipal, procesos: procesos) else { return false }
            return el.enUso == actual.enUso && el.cambioAnalizado == actual.cambioAnalizado
        }
        guard maximo, el.soloEnConjuntoAPFS, el.marcable, !el.desmarcadoAMano, el.riesgo == .seguro,
              el.nivel == .maximo, let cambio = el.cambioAnalizado,
              case .proyecto(_, let proyecto) = el.enUso, Rutas.real(URL(fileURLWithPath: proyecto)) == proyecto,
              Escaner.bloqueoNode(proyecto + "/node_modules", raiz: proyecto, hasta: el.creadoParaAnalisis),
              tienePareja(el, en: lote, exitosos: exitosos),
              el.rutaPrincipal.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
                == Rutas.enHome("Library/Caches").path else { return false }
        var st = stat()
        guard lstat(proyecto + "/node_modules/electron", &st) != 0, errno == ENOENT else { return false }
        return comprobar(el.rutaPrincipal) == cambio
    }

    /// El manifiesto se compara con lo que realmente hay en disco. Nunca se usa
    /// una ruta tomada del manifiesto para decidir qué abrir, recorrer o borrar.
    static func comprobar(_ version: URL, copia: URL? = nil, ahora: Date = Date()) -> Date? {
        let fm = FileManager.default
        let nombre = version.lastPathComponent
        let dist = version.appendingPathComponent("dist", isDirectory: true)
        var raiz = stat()
        guard nombre.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+-darwin-(arm64|x64)$"#, options: .regularExpression) != nil,
              lstat(version.path, &raiz) == 0, raiz.st_mode & S_IFMT == S_IFDIR, raiz.st_uid == getuid(),
              Rutas.real(version) == version.path,
              let hijos = try? fm.contentsOfDirectory(atPath: version.path), Set(hijos) == ["dist", "files.sha256"],
              Rutas.real(dist) == dist.path, let componentes = try? fm.contentsOfDirectory(atPath: dist.path),
              Set(componentes) == ["Electron.app", "LICENSE", "LICENSES.chromium.html", "version"] else { return nil }
        var ultimo = max(raiz.st_mtimespec.tv_sec, raiz.st_ctimespec.tv_sec)
        let limite = Int(ahora.addingTimeInterval(-Escaner.esperaProyecto).timeIntervalSince1970)
        func datos(_ url: URL, maximo: Int) -> String? {
            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
            guard fd >= 0 else { return nil }
            let archivo = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? archivo.close() }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_dev == raiz.st_dev, st.st_uid == getuid(), st.st_nlink == 1,
                  st.st_mode & S_IFMT == S_IFREG, st.st_flags & UInt32(SF_DATALESS) == 0,
                  st.st_size > 0, st.st_size <= maximo,
                  let d = try? archivo.read(upToCount: maximo), d.count == st.st_size else { return nil }
            ultimo = max(ultimo, st.st_mtimespec.tv_sec, st.st_ctimespec.tv_sec)
            return String(data: d, encoding: .utf8)
        }
        guard ultimo <= limite, let v = datos(dist.appendingPathComponent("version"), maximo: 64),
              v == String(nombre.prefix(while: { $0 != "-" })),
              let inventario = datos(version.appendingPathComponent("files.sha256"), maximo: 1_000_000),
              ultimo <= limite else { return nil }
        let filas = inventario.split(separator: "\n").map(String.init)
        var pendientes = Set(filas)
        guard filas.count == pendientes.count, filas.count <= 10_000 else { return nil }
        var total: Int64 = 0
        func contrastar(_ url: URL, relativa: String, nivel: Int) -> Bool {
            var st = stat()
            guard nivel <= 40, !pendientes.isEmpty, lstat(url.path, &st) == 0,
                  st.st_dev == raiz.st_dev, st.st_uid == getuid(), st.st_flags & UInt32(SF_DATALESS) == 0,
                  !Seguridad.nombreProtegido(url.lastPathComponent), !relativa.contains("\n") else { return false }
            ultimo = max(ultimo, st.st_mtimespec.tv_sec, st.st_ctimespec.tv_sec)
            guard ultimo <= limite else { return false }
            let entrada = String(st.st_mode & 0o7777, radix: 8) + " " + relativa
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                guard pendientes.remove("d " + entrada) != nil, let nombres = try? fm.contentsOfDirectory(atPath: url.path),
                      nombres.count <= pendientes.count else { return false }
                return nombres.allSatisfy { hijo in
                    let ruta = relativa.isEmpty ? hijo : relativa + "/" + hijo
                    return contrastar(url.appendingPathComponent(hijo), relativa: ruta, nivel: nivel + 1)
                }
            case S_IFREG:
                // Antes de proponerlo, cada archivo debe ser el clon íntegro de
                // su homólogo en el paquete, sin otra referencia fuera del par.
                if let copia {
                    let otro = copia.appendingPathComponent(relativa)
                    var par = stat()
                    guard lstat(otro.path, &par) == 0, par.st_mode & S_IFMT == S_IFREG,
                          par.st_uid == getuid(), par.st_dev == st.st_dev, par.st_ino != st.st_ino,
                          par.st_nlink == 1, par.st_size == st.st_size, Rutas.real(otro) == otro.path,
                          let a = Privado.consultar(url.path), let b = Privado.consultar(otro.path),
                          a.clon != 0, a.clon == b.clon, a.copias == 2, b.copias == 2,
                          a.privado == 0, b.privado == 0 else { return false }
                }
                guard st.st_nlink == 1, st.st_size <= 1_000_000_000 - total, let huella = Huella.sha256(url) else { return false }
                total += st.st_size
                return pendientes.remove("f \(entrada) \(huella)") != nil
            case S_IFLNK:
                guard let destino = try? fm.destinationOfSymbolicLink(atPath: url.path),
                      !destino.hasPrefix("/"), !destino.split(separator: "/").contains(".."),
                      Rutas.real(url).hasPrefix(dist.path + "/") else { return false }
                return pendientes.remove("l \(entrada) -> \(destino)") != nil
            default: return false
            }
        }
        guard contrastar(dist, relativa: "", nivel: 0), pendientes.isEmpty else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(ultimo))
    }
}
