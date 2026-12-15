import CryptoKit
import Darwin
import Foundation

extension Elemento {
    /// Clonar primero para que la compresión de otras bibliotecas de la
    /// sesión no invalide las dos horas de reposo. Ambos extremos quedan
    /// excluidos de la compresión para conservar los bloques compartidos.
    var originalesSIGA: [String] {
        guard dueno == "SIGA", case .clonar(let grupo) = accion else { return [] }
        return [grupo.original.ruta] + grupo.otros.map(\.original.ruta)
    }
}

extension Escaner {
    func optimizarSIGAMaximo(_ c: Contexto) -> [Elemento] {
        let sesiones = Array(c.indice.tmp.filter(OptimizacionSIGA.reservada).sorted().prefix(256))
        let individuales = sesiones.flatMap {
            OptimizacionSIGA.analizar($0, procesos: c.procesos)
        }
        return individuales + OptimizacionSIGA.entreSesiones(sesiones, procesos: c.procesos)
    }
}

/// Las sesiones de pruebas pueden contener una base real, un repositorio, perfiles y entregables.
/// El nombre únicamente reserva la raíz frente al clasificador general de temporales.
enum OptimizacionSIGA {
    private static let id = "Pruebas de SIGA"
    private static let espera: TimeInterval = 7200
    private static let python = "siga_recon/python/"
    private static let venv = "siga_semantic/venv/lib/"
    private static let compilado = "/backend/target/classes/static/"
    private static let fuente = "/backend/src/main/resources/static/"
    private static let entrePruebas = "recursos estáticos entre sesiones"
    private static let paquetes = "SIGA · Paquetes JAR de una prueba de Maven"
    private static let extensionesPython: Set<String> = ["py", "pyi", "onnx", "so", "h", "c", "csv", "txt"]

    static func reservada(_ ruta: String) -> Bool {
        let nombre = Rutas.nombre(ruta).lowercased()
        return Rutas.padre(ruta) == Rutas.tmp && (nombre.hasPrefix("siga-") || nombre.hasPrefix("siga_"))
    }

    private static func coincide(_ valor: String, _ patron: String) -> Bool {
        valor.range(of: patron, options: .regularExpression) != nil
    }

    static func sesion(_ nombre: String) -> Bool {
        ["siga_recon", "siga_semantic", "siga-astra-captures"].contains(nombre)
        || coincide(nombre, #"^siga-[a-z0-9-]{1,64}\.[A-Za-z0-9]{6,16}\z"#)
    }

    private static func zona(_ ruta: String) -> String? {
        guard ruta.hasPrefix(Rutas.tmp + "/"),
              let nombre = ruta.dropFirst(Rutas.tmp.count + 1).split(separator: "/").first,
              sesion(String(nombre)) else { return nil }
        return Rutas.tmp + "/" + nombre
    }

    /// Comprobar la ruta completa sin resolver enlaces. El directorio compartido /tmp no
    /// demuestra propiedad de los subdirectorios. Ningún padre puede ser modificable por terceros.
    private static func propio(_ ruta: String, carpeta: Bool = false) -> Bool {
        guard let raiz = zona(ruta), !ruta.contains("//"), !ruta.contains("\\"),
              !ruta.contains("\n"), !ruta.contains("\r"), !ruta.contains("\t"),
              !Evaluador.pareceRespaldo(ruta) else { return false }
        let partes = ruta.dropFirst(Rutas.tmp.count + 1).components(separatedBy: "/")
        guard partes.count <= 32, partes.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".."
            && !Seguridad.nombreProtegido($0) }) else { return false }
        var base = stat()
        guard lstat(Rutas.tmp, &base) == 0, base.st_mode & S_IFMT == S_IFDIR else { return false }
        var p = Rutas.tmp
        for (i, parte) in partes.enumerated() {
            p += "/" + parte
            var s = stat()
            guard lstat(p, &s) == 0, s.st_dev == base.st_dev, s.st_uid == getuid(),
                  s.st_flags & Clonador.banderasProhibidas == 0 else { return false }
            if carpeta || i < partes.count - 1 {
                guard s.st_mode & S_IFMT == S_IFDIR, s.st_mode & 0o022 == 0 else { return false }
            } else {
                guard p != raiz, s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1,
                      s.st_mode & 0o6022 == 0, s.st_size > 0 else { return false }
            }
        }
        return true
    }

    private static func leer(_ ruta: String, limite: Int = 1_000_000, prefijo: Bool = false) -> Data? {
        guard propio(ruta) else { return nil }
        let fd = open(ruta, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? h.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_uid == getuid(), s.st_mode & S_IFMT == S_IFREG,
              s.st_nlink == 1, s.st_size > 0, (prefijo || s.st_size <= limite) else { return nil }
        let cantidad = min(Int(s.st_size), limite)
        let estado = Compresor.EstadoArchivo(s)
        guard let datos = try? h.read(upToCount: cantidad), datos.count == cantidad,
              fstat(fd, &s) == 0, estado.sinCambios(desde: .init(s)),
              let actual = Compresor.EstadoArchivo(ruta: ruta), estado.sinCambios(desde: actual) else { return nil }
        return datos
    }

    private static func hijos(_ ruta: String) -> [String] {
        guard propio(ruta, carpeta: true),
              let lista = try? FileManager.default.contentsOfDirectory(atPath: ruta),
              lista.count <= 4096 else { return [] }
        return lista.sorted().map { ruta + "/" + $0 }
    }

    private static func archivos(_ ruta: String, profundidad: Int = 12, limite: Int = 5000) -> [String] {
        var lista = [String]()
        var pendientes = [(ruta, 0)]
        var restantes = limite
        while let (dir, nivel) = pendientes.popLast() {
            let entradas = hijos(dir)
            restantes -= entradas.count
            guard restantes >= 0 else { return [] }
            for p in entradas {
                var s = stat()
                guard lstat(p, &s) == 0 else { continue }
                if s.st_mode & S_IFMT == S_IFDIR && nivel < profundidad { pendientes.append((p, nivel + 1)) }
                if s.st_mode & S_IFMT == S_IFREG { lista.append(p) }
            }
        }
        return lista
    }

    private static func bytesPrivados(_ p: String) -> Int64 {
        guard let estado = Compresor.EstadoArchivo(ruta: p), estado.esRegular, estado.enlaces == 1,
              estado.banderas & UInt32(UF_COMPRESSED) == 0,
              let info = Privado.consultar(p) else { return 0 }
        return min(estado.ocupa, info.privado)
    }

    private static func libre(_ raiz: String, _ procesos: Procesos) -> Bool {
        procesos.fiable && procesos.quienUsa(.carpetaTemporal(nombre: id, raiz: raiz)) == nil
            && procesos.quienUsa(.proyecto(nombre: id, raiz: raiz)) == nil
            && procesos.abiertos.hayAbierto(dentroDe: raiz) == nil
    }

    private static func quieta(_ p: String, hasta: Date) -> Bool {
        guard propio(p, carpeta: true), let t = SesionAndroidTemporal.ultimoCambio(p) else { return false }
        return t <= hasta
    }

    static func esGrupo(_ el: Elemento) -> Bool {
        if case .carpetaTemporal(let nombre, _) = el.enUso, nombre == id { return true }
        if el.dueno == "SIGA" { return true }
        // La compresión de bibliotecas temporales conserva su propia validación, incluso
        // dentro de SIGA. El permiso especial solo alcanza borrados y destinos de clones.
        if case .clonar(let grupo) = el.accion {
            return grupo.todasLasCopias.contains { zona($0.ruta) != nil }
        }
        return el.accion == .borrar && el.rutas.contains { zona($0.path) != nil }
    }

    /// El lote confirmado no crece. Se exigen de nuevo los mismos marcadores, pares y rutas.
    static func permite(_ el: Elemento, maximo: Bool, procesos: Procesos, ahora: Date = Date()) -> Bool {
        guard esGrupo(el) else { return true }
        guard maximo, el.nivel == .maximo || (el.nivel == .nunca && esPaqueteMaven(el)),
              el.dueno == "SIGA", !el.rutas.isEmpty,
              case .carpetaTemporal(let nombre, let raiz) = el.enUso, nombre == id,
              zona(raiz) == raiz, libre(raiz, procesos) else { return false }
        if case .clonar(let union) = el.accion, el.nombre == "SIGA · Unir \(entrePruebas) idénticos" {
            let grupos = [Clonacion(original: union.original, copias: union.copias, apps: union.apps)] + union.otros
            let hasta = min(ahora.addingTimeInterval(-espera), el.creadoParaAnalisis)
            var directorios = Set<String>(), sesiones = Set<String>()
            var pares = [Par]()
            for grupo in grupos {
                guard grupoClonable(grupo), let destino = grupo.copias.first?.ruta, zona(destino) == raiz,
                      parejaEstatica(grupo.original.ruta, destino) else { return false }
                for p in [grupo.original.ruta, destino] {
                    guard let sesion = zona(p), let corte = p.range(of: fuente) else { return false }
                    sesiones.insert(sesion)
                    directorios.insert(String(p[..<corte.upperBound].dropLast()))
                }
                pares.append(Par(origen: grupo.original.ruta, destino: destino, hash: nil))
            }
            guard sesiones.allSatisfy({ libre($0, procesos) }),
                  directorios.allSatisfy({ quieta($0, hasta: hasta) }),
                  let nuevo = clonar(pares, raiz: raiz, tipo: entrePruebas) else { return false }
            return nuevo.accion == el.accion && nuevo.rutas == el.rutas && nuevo.riesgo == el.riesgo
        }
        if esPaqueteMaven(el) {
            // El lote puede haber retirado ya las clases de esta prueba. Validar de nuevo
            // los JAR, su POM y los metadatos del empaquetado, que quedan fuera de ese paso.
            guard let limite = el.cambioAnalizado, limite <= el.creadoParaAnalisis else { return false }
            let hasta = min(limite, ahora.addingTimeInterval(-espera))
            return bases(raiz).contains { base in
                guard let nuevo = paqueteMaven(base + "/backend", raiz: raiz, hasta: hasta) else { return false }
                return nuevo.rutas == el.rutas && nuevo.tamanosRutas == el.tamanosRutas && nuevo.riesgo == el.riesgo
            }
        }
        return analizar(raiz, procesos: procesos, ahora: ahora).contains { nuevo in
            nuevo.accion == el.accion && nuevo.rutas == el.rutas && nuevo.riesgo == el.riesgo
                && nuevo.nombre == el.nombre && nuevo.copiasExigidas == el.copiasExigidas
                && (nuevo.cambioAnalizado ?? .distantPast) <= el.creadoParaAnalisis
        }
    }

    private static func bases(_ raiz: String) -> [String] {
        var bases = [raiz, raiz + "/project"]
        if Rutas.nombre(raiz) == "siga-astra-captures" {
            for dir in hijos(raiz).prefix(32) where coincide(Rutas.nombre(dir), #"^runtime\.[A-Za-z0-9]{6,16}\z"#) {
                bases += [dir, dir + "/source"]
            }
        }
        return bases.filter { propio($0, carpeta: true) }
    }

    static func analizar(_ raiz: String, procesos: Procesos, ahora: Date = Date()) -> [Elemento] {
        guard reservada(raiz), zona(raiz) == raiz, propio(raiz, carpeta: true),
              libre(raiz, procesos) else { return [] }
        let hasta = ahora.addingTimeInterval(-espera)
        if Rutas.nombre(raiz) == "siga_semantic" {
            return paquetesPython(raiz, procesos: procesos, hasta: hasta)
        }
        let bases = bases(raiz)
        var resultado = [Elemento]()
        for base in bases {
            let backend = base + "/backend"
            let estaticos = backend + "/target/classes/static"
            if propio(backend + "/pom.xml"), quieta(estaticos, hasta: hasta),
               quieta(backend + "/src/main/resources/static", hasta: hasta) {
                let pares = archivos(estaticos).compactMap { destino -> Par? in
                    guard let origen = origenDeClon(destino) else { return nil }
                    return Par(origen: origen, destino: destino, hash: nil)
                }
                if let el = clonar(pares, raiz: raiz, tipo: "recursos de Maven") { resultado.append(el) }
            }
        }
        guard let ultimo = SesionAndroidTemporal.ultimoCambio(raiz), ultimo <= hasta else { return resultado }
        if Rutas.nombre(raiz).hasPrefix("siga-tools.") {
            return maven(raiz, ultimo: ultimo).map { [$0] } ?? []
        }
        var temporales = [String](), informes = [String]()
        for base in bases {
            temporales += cachesDelNavegador(base)
            temporales += clases(base + "/backend")
            informes += intermediosMaven(base + "/backend")
            if let paquete = paqueteMaven(base + "/backend", raiz: raiz, hasta: ultimo) {
                resultado.append(paquete)
            }
        }
        if var el = limpiar(temporales + informes, raiz: raiz, ultimo: ultimo) {
            if !informes.isEmpty {
                el.nombre = "SIGA · Cachés, clases e informes de pruebas de Maven"
                el.consecuencia = "Los informes de cobertura y pruebas se generarán de nuevo al repetir las pruebas. Se conservan las fuentes y los paquetes JAR."
            }
            resultado.append(el)
        }
        return resultado
    }

    // MARK: - Copias APFS

    private struct Par {
        let origen: String
        let destino: String
        let hash: String?
    }

    /// Un recurso con copia en target ya participa en el lote de Maven de su sesión.
    /// Solo se cruzan archivos estáticos del mismo nombre relativo en pruebas distintas.
    private static func recurso(_ ruta: String) -> String? {
        guard let raiz = zona(ruta), propio(ruta), let corte = ruta.range(of: fuente),
              ["js", "css", "map"].contains(URL(fileURLWithPath: ruta).pathExtension) else { return nil }
        let base = String(ruta[..<corte.lowerBound])
        guard base == raiz || base == raiz + "/project" ||
            (Rutas.nombre(raiz) == "siga-astra-captures"
                && coincide(String(base.dropFirst(raiz.count)), #"^/runtime\.[A-Za-z0-9]{6,16}/source\z"#)),
              propio(base + "/backend/pom.xml") else { return nil }
        let relativo = String(ruta[corte.upperBound...])
        var st = stat()
        guard lstat(base + compilado + relativo, &st) != 0, errno == ENOENT else { return nil }
        return relativo
    }

    private static func parejaEstatica(_ origen: String, _ destino: String) -> Bool {
        guard let a = zona(origen), let b = zona(destino), a < b,
              let nombre = recurso(origen) else { return false }
        return recurso(destino) == nombre
    }

    static func entreSesiones(_ raices: [String], procesos: Procesos, ahora: Date = Date()) -> [Elemento] {
        guard procesos.fiable, raices.count > 1 else { return [] }
        let hasta = ahora.addingTimeInterval(-espera)
        var presupuesto = 384 * 1024 * 1024
        var originales = [String: String](), porSesion = [String: [Par]]()
        for raiz in Set(raices).sorted().prefix(256) where zona(raiz) == raiz && libre(raiz, procesos) {
            for base in bases(raiz) {
                let dir = base + String(fuente.dropLast())
                guard propio(base + "/backend/pom.xml"), quieta(dir, hasta: hasta) else { continue }
                for p in archivos(dir).sorted() {
                    guard let nombre = recurso(p), let estado = Compresor.EstadoArchivo(ruta: p),
                          estado.tamano >= 4096, estado.tamano <= 32 * 1024 * 1024,
                          estado.tamano <= presupuesto else { continue }
                    presupuesto -= Int(estado.tamano)
                    guard let datos = leer(p, limite: Int(estado.tamano)) else { continue }
                    let clave = nombre + ":" + huella(datos)
                    if let original = originales[clave] {
                        if zona(original) != raiz {
                            porSesion[raiz, default: []].append(Par(origen: original, destino: p, hash: nil))
                        }
                    } else {
                        originales[clave] = p
                    }
                }
            }
        }
        // El origen se elige en orden ascendente. Procesar primero sus destinos
        // evita actualizar la fecha de un directorio que sigue siendo fuente.
        return porSesion.keys.sorted(by: >).compactMap { raiz in
            clonar(porSesion[raiz] ?? [], raiz: raiz, tipo: entrePruebas)
        }
    }

    private static func origenDeClon(_ destino: String) -> String? {
        guard let raiz = zona(destino), propio(destino) else { return nil }
        let rel = String(destino.dropFirst(raiz.count))
        let ext = URL(fileURLWithPath: destino).pathExtension
        if let corte = rel.range(of: compilado), ["js", "css", "map"].contains(ext) {
            let proyecto = String(rel[..<corte.lowerBound])
            guard proyecto.isEmpty || proyecto == "/project" ||
                (Rutas.nombre(raiz) == "siga-astra-captures" && coincide(proyecto, #"^/runtime\.[A-Za-z0-9]{6,16}/source\z"#)),
                  propio(raiz + proyecto + "/backend/pom.xml") else { return nil }
            return raiz + proyecto + fuente + rel[corte.upperBound...]
        }
        guard destino.hasPrefix(Rutas.tmp + "/" + venv),
              let corte = rel.range(of: #"^/venv/lib/python3\.[0-9]{1,2}/site-packages/"#, options: .regularExpression),
              extensionesPython.contains(ext), propio(raiz + "/venv/pyvenv.cfg") else { return nil }
        return Rutas.tmp + "/" + python + rel[corte.upperBound...]
    }

    static func destinoDeClon(_ ruta: String) -> Bool {
        if recurso(ruta) != nil { return true }
        guard let original = origenDeClon(ruta) else { return false }
        return propio(original)
    }

    static func grupoClonable(_ g: Clonacion) -> Bool {
        guard !g.apps, g.otros.isEmpty, g.copias.count == 1, let copia = g.copias.first,
              copia.ruta.hasPrefix(Rutas.tmp + "/siga"),
              origenDeClon(copia.ruta) == g.original.ruta || parejaEstatica(g.original.ruta, copia.ruta),
              propio(g.original.ruta), access(Rutas.padre(copia.ruta), W_OK) == 0 else { return false }
        return true
    }

    private static func clonar(_ pares: [Par], raiz: String, tipo: String) -> Elemento? {
        var grupos = [Clonacion](), piezas = [PrevisionCompresion.Archivo]()
        var presupuesto = 192 * 1024 * 1024
        var vistos = Set<String>()
        for par in pares.sorted(by: { $0.destino < $1.destino }) {
            guard vistos.insert(par.destino).inserted,
                  (tipo == entrePruebas ? parejaEstatica(par.origen, par.destino) : origenDeClon(par.destino) == par.origen),
                  propio(par.origen), let origen = Compresor.EstadoArchivo(ruta: par.origen),
                  let destino = Compresor.EstadoArchivo(ruta: par.destino),
                  origen.inodo != destino.inodo, origen.tamano == destino.tamano,
                  destino.tamano >= 4096, destino.tamano <= 32 * 1024 * 1024,
                  destino.tamano <= presupuesto, access(Rutas.padre(par.destino), W_OK) == 0 else { continue }
            let bytes = bytesPrivados(par.destino)
            guard bytes >= 4096 else { continue }
            presupuesto -= Int(destino.tamano)
            guard let a = leer(par.origen, limite: 32 * 1024 * 1024),
                  let b = leer(par.destino, limite: 32 * 1024 * 1024), a == b,
                  par.hash == nil || par.hash == huella(a) else { continue }
            grupos.append(Clonacion(original: .init(ruta: par.origen, tamano: origen.tamano, modificado: origen.modificado),
                                    copias: [.init(ruta: par.destino, tamano: destino.tamano, modificado: destino.modificado)]))
            piezas.append(.init(ruta: par.destino, ahorro: bytes, estado: destino))
        }
        guard let inicio = grupos.first else { return nil }
        let total = piezas.reduce(Int64(0)) { $0 + $1.ahorro }
        let union = Clonacion(original: inicio.original, copias: inicio.copias, otros: Array(grupos.dropFirst()))
        return Elemento(nombre: "SIGA · Unir \(tipo) idénticos", detalle: "\(grupos.count) copias de pruebas verificadas byte a byte.",
                        consecuencia: "Las copias conservan sus rutas y comparten bloques con sus originales en APFS.",
                        rutas: piezas.map { URL(fileURLWithPath: $0.ruta) }, tamanoFijo: total,
                        categoria: .duplicados, riesgo: .seguro, seleccionado: true, accion: .clonar(union),
                        motivos: [.bien("square.on.square", "Sin borrar", "Solo cambian copias idénticas en las pruebas de SIGA.")],
                        enUso: .carpetaTemporal(nombre: id, raiz: raiz), dueno: "SIGA", nivel: .maximo, costes: [.tiempoCPU],
                        prevision: PrevisionCompresion(piezas, ocupan: total))
    }

    private static func huella(_ datos: Data) -> String {
        "sha256=" + Data(SHA256.hash(data: datos)).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }

    private static func paquetesPython(_ raiz: String, procesos: Procesos, hasta: Date) -> [Elemento] {
        let original = Rutas.tmp + "/siga_recon"
        let origen = original + "/python"
        guard libre(original, procesos), quieta(original, hasta: hasta), quieta(raiz, hasta: hasta),
              propio(raiz + "/venv/pyvenv.cfg") else { return [] }
        var pares = [Par]()
        for version in hijos(raiz + "/venv/lib").prefix(4) where coincide(Rutas.nombre(version), #"^python3\.[0-9]{1,2}\z"#) {
            let instalacion = version + "/site-packages"
            for paquete in hijos(instalacion).prefix(128) where paquete.hasSuffix(".dist-info") {
                let nombre = Rutas.nombre(paquete)
                guard let a = leer(origen + "/" + nombre + "/RECORD", limite: 2_000_000),
                      let b = leer(paquete + "/RECORD", limite: 2_000_000) else { continue }
                let registros = Set(String(decoding: a, as: UTF8.self).split(whereSeparator: \.isNewline))
                for linea in String(decoding: b, as: UTF8.self).split(whereSeparator: \.isNewline) where registros.contains(linea) {
                    let campos = linea.split(separator: ",", omittingEmptySubsequences: false)
                    guard campos.count == 3, campos[1].hasPrefix("sha256="), let bytes = Int(campos[2]), bytes >= 4096,
                          campos[0].utf8.count < 512, !campos[0].contains(".."), !campos[0].hasPrefix("/"),
                          extensionesPython.contains(URL(fileURLWithPath: String(campos[0])).pathExtension) else { continue }
                    guard pares.count < 4096 else { return [] }
                    pares.append(Par(origen: origen + "/" + campos[0], destino: instalacion + "/" + campos[0], hash: String(campos[1])))
                }
            }
        }
        return clonar(pares, raiz: raiz, tipo: "paquetes de Python").map { [$0] } ?? []
    }

    // MARK: - Borrado limitado a archivos individuales reconocidos.

    /// El SHA-512 local no basta por sí solo. Se compara cada archivo de la descarga con su
    /// instalación y se exige que se conserve hasta el instante de retirar el .tgz, sin extraerlo.
    private static func maven(_ raiz: String, ultimo: Date) -> Elemento? {
        let descarga = raiz + "/maven.tgz"
        let paquetes = hijos(raiz).filter { coincide(Rutas.nombre($0), #"^apache-maven-[34]\.[0-9]{1,2}\.[0-9]{1,2}\z"#) }
        guard paquetes.count == 1, let dir = paquetes.first, propio(dir, carpeta: true),
              let hash = leer(raiz + "/maven.sha512", limite: 132),
              let archivo = leer(descarga, limite: 16 * 1024 * 1024),
              String(decoding: hash, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                == SHA512.hash(data: archivo).map({ String(format: "%02x", $0) }).joined(),
              let tar = CargoVerificado.descomprimir(archivo),
              let entradas = CargoVerificado.inventario(tar, paquete: Rutas.nombre(dir), admitirDirectorios: true),
              entradas.count <= 512, entradas["bin/mvn"] != nil,
              entradas["lib/maven-core-" + Rutas.nombre(dir).dropFirst("apache-maven-".count) + ".jar"] != nil,
              var el = limpiar([descarga], raiz: raiz, ultimo: ultimo) else { return nil }
        for (nombre, rango) in entradas.sorted(by: { $0.key < $1.key }) {
            let ruta = dir + "/" + nombre
            guard let datos = leer(ruta, limite: rango.count), datos.elementsEqual(tar[rango]) else { return nil }
            let sha = SHA256.hash(data: datos).map { String(format: "%02x", $0) }.joined()
            el.copiasExigidas.append(.init(ruta: ruta, de: descarga, tamano: Int64(datos.count), huella: sha))
        }
        el.nombre = "SIGA · Descarga de Maven ya instalada"
        el.consecuencia = "Se conserva la instalación completa de Maven. Solo se retira el archivo maven.tgz verificado."
        return el
    }

    private static func cachesDelNavegador(_ base: String) -> [String] {
        var rutas = [String]()
        for perfil in hijos(base) where coincide(Rutas.nombre(perfil), #"^(profile|brave(?:-[A-Za-z0-9]{6,16})?)\z"#) {
            guard propio(perfil + "/Local State"), propio(perfil + "/Default/Preferences") else { continue }
            for relativo in ["Cache/Cache_Data", "Code Cache/js", "Code Cache/wasm", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache"] {
                for p in hijos(perfil + "/Default/" + relativo) {
                    let n = Rutas.nombre(p)
                    let bloque = coincide(n, #"^data_[0-3]\z"#)
                    let entrada = coincide(n, #"^[0-9a-f]{16}_[01]\z"#)
                    guard bloque || entrada || n == "index", let datos = leer(p, limite: 8, prefijo: true) else { continue }
                    if (bloque && datos.starts(with: [0xc3, 0xca, 0x04, 0xc1]))
                        || (n == "index" && datos.starts(with: [0xc3, 0xca, 0x03, 0xc1]))
                        || (!bloque && datos.elementsEqual([0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc])) {
                        rutas.append(p)
                    }
                }
            }
        }
        return rutas
    }

    static func esPaqueteMaven(_ el: Elemento) -> Bool {
        el.dueno == "SIGA" && el.nombre == paquetes && el.accion == .borrar && el.riesgo == .revisar
    }

    /// El artefacto empaquetado podría ser una entrega. Solo se ofrece el par original y
    /// reempaquetado de Spring Boot, sin marcar y con destino obligatorio a la Papelera.
    private static func paqueteMaven(_ backend: String, raiz: String, hasta: Date) -> Elemento? {
        let destino = backend + "/target"
        let propiedades = destino + "/maven-archiver/pom.properties"
        guard propio(backend + "/pom.xml"),
              let datos = leer(propiedades, limite: 8192), let texto = String(data: datos, encoding: .utf8) else { return nil }
        var campos = [String: String]()
        for linea in texto.split(whereSeparator: \.isNewline) where !linea.hasPrefix("#") {
            let partes = linea.split(separator: "=", maxSplits: 1)
            guard partes.count == 2, campos.updateValue(String(partes[1]), forKey: String(partes[0])) == nil else { return nil }
        }
        guard let nombre = campos["artifactId"], let version = campos["version"],
              let grupo = campos["groupId"], [nombre, version, grupo].allSatisfy({
                  coincide($0, #"^[A-Za-z0-9][A-Za-z0-9._-]{0,100}\z"#)
              }) else { return nil }
        let jar = destino + "/" + nombre + "-" + version + ".jar"
        let original = jar + ".original"
        let control = [backend + "/pom.xml", propiedades, jar, original]
        guard control.allSatisfy({ ruta in
            guard propio(ruta), let cambio = SesionAndroidTemporal.ultimoCambio(ruta) else { return false }
            return cambio <= hasta
        }), quieta(backend + "/src", hasta: hasta),
           let a = Escaner.inventarioJAR(original), let b = Escaner.inventarioJAR(jar),
           a["META-INF/MANIFEST.MF"] != nil, b["META-INF/MANIFEST.MF"] != nil,
           a["META-INF/maven/\(grupo)/\(nombre)/pom.properties"] != nil,
           b.keys.contains(where: { $0.hasPrefix("BOOT-INF/lib/") && $0.hasSuffix(".jar") }) else { return nil }
        let clases = a.keys.filter { $0.hasSuffix(".class") && !$0.hasPrefix("META-INF/") }
        guard !clases.isEmpty, clases.allSatisfy({ nombre in
            guard let inicial = a[nombre], let final = b["BOOT-INF/classes/" + nombre] else { return false }
            return inicial == final
        }), clases.contains(where: { propio(backend + "/src/main/java/" + $0.dropLast(6) + ".java") }),
           var el = limpiar([jar, original], raiz: raiz, ultimo: hasta), el.rutas.count == 2 else { return nil }
        el.nombre = paquetes
        el.detalle = "Se encontró el JAR de \(nombre) \(version) y su original en \(Rutas.nombre(raiz))."
        el.consecuencia = "Ambos paquetes pasarán a la Papelera. Consérvalos si necesitas distribuir esa compilación."
        el.riesgo = .revisar
        el.nivel = .nunca
        el.seleccionado = false
        el.motivos = [.aviso("shippingbox", "Posible entrega", "Solo se retiran estos dos archivos si lo eliges.")]
        return el
    }

    /// Cada formato se reconoce por su estructura dentro de target. No se retira
    /// el árbol de informes entero ni los metadatos que acreditan los JAR.
    private static func intermediosMaven(_ backend: String) -> [String] {
        guard propio(backend + "/pom.xml"), propio(backend + "/src", carpeta: true) else { return [] }
        let target = backend + "/target"
        var rutas = [String]()
        func texto(_ ruta: String) -> String {
            leer(ruta, limite: 8192, prefijo: true).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        for (fase, dir) in [("compile", "main"), ("testCompile", "test")] {
            let base = target + "/maven-status/maven-compiler-plugin/" + fase + "/default-" + fase
            for nombre in ["createdFiles.lst", "inputFiles.lst"] {
                let lista = base + "/" + nombre
                guard let datos = leer(lista), let s = String(data: datos, encoding: .utf8) else { continue }
                let lineas = s.split(whereSeparator: \.isNewline)
                if !lineas.isEmpty, lineas.allSatisfy({ linea in
                    if nombre == "inputFiles.lst" {
                        return linea.contains("/src/" + dir + "/java/") && linea.hasSuffix(".java")
                    }
                    return coincide(String(linea), #"^[a-zA-Z0-9_$/]+\.class\z"#)
                }) { rutas.append(lista) }
            }
        }
        let jacoco = target + "/jacoco.exec"
        if let cabecera = leer(jacoco, limite: 6, prefijo: true), cabecera.starts(with: [1, 0xc0, 0xc0, 0x10, 7, 0x10]) {
            rutas.append(jacoco)
        }
        let informe = target + "/site/jacoco"
        if texto(informe + "/jacoco.xml").contains("-//JACOCO//DTD Report") {
            rutas.append(informe + "/jacoco.xml")
            if texto(informe + "/jacoco.csv").hasPrefix("GROUP,PACKAGE,CLASS,INSTRUCTION_MISSED,") {
                rutas.append(informe + "/jacoco.csv")
            }
            for p in archivos(informe) where p.hasSuffix(".html") {
                let inicio = texto(p)
                if inicio.contains("name=\"generator\" content=\"JaCoCo") && inicio.contains("report.css") {
                    rutas.append(p)
                }
            }
        }
        for xml in hijos(target + "/surefire-reports") {
            let nombre = Rutas.nombre(xml)
            guard coincide(nombre, #"^TEST-[A-Za-z0-9_.$]+\.xml\z"#) else { continue }
            let prueba = String(nombre.dropFirst(5).dropLast(4))
            let inicio = texto(xml)
            guard inicio.contains("<testsuite "), inicio.contains("name=\"\(prueba)\""),
                  inicio.contains("surefire-test-report") else { continue }
            rutas.append(xml)
            let resumen = target + "/surefire-reports/" + prueba + ".txt"
            let registro = texto(resumen)
            if registro.contains("Test set: " + prueba), registro.contains("Tests run: ") { rutas.append(resumen) }
        }
        return rutas
    }

    private static func clases(_ backend: String) -> [String] {
        guard propio(backend + "/pom.xml") else { return [] }
        var rutas = [String]()
        for (carpeta, codigo) in [("classes", "main"), ("test-classes", "test")] {
            let dir = backend + "/target/" + carpeta
            for p in archivos(dir) where p.hasSuffix(".class") {
                let nombre = String(p.dropFirst(dir.count + 1).dropLast(6))
                guard let tipo = nombre.split(separator: "$").first,
                      propio(backend + "/src/" + codigo + "/java/" + tipo + ".java"),
                      let cabecera = leer(p, limite: 8, prefijo: true), cabecera.count == 8,
                      cabecera.starts(with: [0xca, 0xfe, 0xba, 0xbe]), cabecera[6] == 0,
                      (45...80).contains(cabecera[7]) else { continue }
                rutas.append(p)
            }
        }
        return rutas
    }

    private static func limpiar(_ candidatos: [String], raiz: String, ultimo: Date) -> Elemento? {
        var rutas = [URL](), tamanos = [Int64]()
        for p in Set(candidatos).sorted() {
            let u = URL(fileURLWithPath: p)
            guard Seguridad.sePuedeBorrar(u), access(Rutas.padre(p), W_OK) == 0 else { continue }
            let bytes = bytesPrivados(p)
            if bytes > 0 { rutas.append(u); tamanos.append(bytes) }
        }
        guard !rutas.isEmpty else { return nil }
        return Elemento(nombre: "SIGA · Cachés de pruebas y clases compiladas",
                        detalle: "\(rutas.count) archivos de \(Rutas.nombre(raiz)) sin actividad durante al menos dos horas.",
                        consecuencia: "La siguiente prueba volverá a compilar o a generar cachés. Se conservan cuentas, fuentes, bases y entregables.",
                        rutas: rutas, tamanosRutas: tamanos, ultimoUso: ultimo, categoria: .sistema, riesgo: .seguro, seleccionado: true,
                        motivos: [.bien("clock", "Prueba sin uso", "Se comprueban de nuevo las cabeceras y la actividad antes de eliminar.")],
                        enUso: .carpetaTemporal(nombre: id, raiz: raiz), dueno: "SIGA", nivel: .maximo,
                        costes: [.tiempoCPU], cambioAnalizado: ultimo, siempreVisible: true)
    }
}
