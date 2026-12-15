import Darwin
import Foundation

extension Escaner {
    /// Sesiones de pruebas con una carpeta de compilación externa a native/target.
    func gananciasLocalesMaximo(_ c: Contexto) -> [Elemento] {
        let proyectos = c.indice.repos.union(["Downloads", "Desktop"].flatMap {
            Rutas.hijos(Rutas.enHome($0)).map(\.path)
        })
        return proyectos.sorted().flatMap { raiz -> [Elemento] in
            guard raiz.hasPrefix(Rutas.home.path + "/"), Rutas.existe(raiz + GananciasLocales.sesion) else { return [] }
            return GananciasLocales.analizar(raiz, procesos: c.procesos)
        }
    }
}

/// rust-next contiene también originales, resultados y copias previas. Solo se
/// seleccionan archivos individuales cuyo formato coincide con el de la herramienta.
enum GananciasLocales {
    static let sesion = "/.openbot-build/rust-next"
    private enum Tipo: String, CaseIterable {
        case rust = "Intermedios de compilación de OpenBot · rust-next"
        case tsx = "Transformaciones de tsx de OpenBot · rust-next"
    }

    private struct Archivo {
        let url: URL
        let bytes: Int64
        let fecha: Date
    }

    private static func leer(_ ruta: String, hasta: Date, prefijo: Int? = nil) -> (Data, stat, Date)? {
        let fd = open(ruta, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let f = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? f.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_uid == getuid(), s.st_nlink == 1,
              s.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
              prefijo != nil || s.st_size <= 8_000_000 else { return nil }
        func segundos(_ t: timespec) -> TimeInterval { Double(t.tv_sec) + Double(t.tv_nsec) / 1e9 }
        let fecha = Date(timeIntervalSince1970: max(segundos(s.st_ctimespec), segundos(s.st_mtimespec)))
        let n = prefijo ?? Int(s.st_size)
        guard fecha <= hasta, s.st_size >= n else { return nil }
        if n == 0 { return (Data(), s, fecha) }
        guard let datos = try? f.read(upToCount: n), datos.count == n else { return nil }
        return (datos, s, fecha)
    }

    private static func nombres(_ ruta: String, patron: String) -> [String] {
        guard CachesMaximo200.directorio(URL(fileURLWithPath: ruta)),
              let lista = try? FileManager.default.contentsOfDirectory(atPath: ruta), lista.count <= 20_000,
              let regex = try? NSRegularExpression(pattern: patron) else { return [] }
        return lista.filter { regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }.sorted()
    }

    private static func candidato(_ ruta: String, _ s: stat, _ fecha: Date) -> Archivo? {
        let url = URL(fileURLWithPath: ruta)
        guard s.st_flags & UInt32(UF_COMPRESSED) == 0, s.st_mode & 0o6113 == 0,
              Seguridad.sePuedeBorrar(url), let actual = Compresor.EstadoArchivo(ruta: ruta),
              actual.sinCambios(desde: .init(s)), let p = Privado.consultar(ruta) else { return nil }
        let bytes = min(actual.ocupa, p.privado)
        return bytes > 0 ? Archivo(url: url, bytes: bytes, fecha: fecha) : nil
    }

    private static func transformaciones(_ raiz: String, hasta: Date) -> [Archivo] {
        let tmp = raiz + sesion + "/tmp/tsx-\(getuid())"
        guard leer(raiz + "/bun.lock", hasta: hasta, prefijo: 1) != nil else { return [] }
        return nombres(tmp, patron: #"^[0-9]{1,12}-[a-f0-9]{40}\z"#).compactMap { nombre in
            let ruta = tmp + "/" + nombre
            guard let (datos, s, fecha) = leer(ruta, hasta: hasta), !datos.isEmpty,
                  let js = try? JSONSerialization.jsonObject(with: datos) as? [String: Any],
                  Set(js.keys) == ["code", "map", "warnings"], js["warnings"] is [Any],
                  let codigo = js["code"] as? String, !codigo.isEmpty,
                  let mapa = js["map"] as? [String: Any], mapa["version"] as? Int == 3,
                  mapa["mappings"] is String, let fuentes = mapa["sources"] as? [String], fuentes.count == 1,
                  fuentes[0].hasPrefix(raiz + "/"), !fuentes[0].split(separator: "/").contains(".."),
                  let contenido = mapa["sourcesContent"] as? [Any], contenido.count == 1,
                  contenido[0] is String || contenido[0] is NSNull
            else { return nil }
            return candidato(ruta, s, fecha)
        }
    }

    private static func intermedios(_ raiz: String, hasta: Date) -> [Archivo] {
        let base = raiz + sesion
        let perfil = base + "/target/release", build = perfil + "/build"
        let firma = Data("Signature: 8a477f597d28d172789f06886806bc55".utf8)
        // Un target con su propio manifiesto lo gestiona la regla normal de proyectos.
        guard !Rutas.existe(base + "/Cargo.toml"), leer(raiz + "/native/Cargo.toml", hasta: hasta, prefijo: 1) != nil,
              leer(base + "/target/CACHEDIR.TAG", hasta: hasta, prefijo: firma.count)?.0 == firma,
              leer(perfil + "/.cargo-lock", hasta: hasta, prefijo: 0) != nil else { return [] }
        var encontrados = [Archivo]()
        for paquete in nombres(build, patron: #"^[a-zA-Z0-9_][a-zA-Z0-9_-]{0,127}\z"#) {
            let carpeta = build + "/" + paquete
            for hash in nombres(carpeta, patron: #"^[0-9a-f]{16}\z"#) {
                let dir = carpeta + "/" + hash
                let nombre = paquete.replacingOccurrences(of: "-", with: "_") + "-" + hash
                let dep = dir + "/out/" + nombre + ".d"
                let esperado = Data((dep + ": " + base + "/cargo/registry/src/").utf8)
                guard leer(dir + "/fingerprint/invoked.timestamp", hasta: hasta, prefijo: 0) != nil,
                      leer(dep, hasta: hasta, prefijo: esperado.count)?.0 == esperado else { continue }
                for (ext, magic) in [("rlib", "!<arch>\n"), ("rmeta", "rust\0\0\0")] {
                    let ruta = dir + "/out/lib" + nombre + "." + ext
                    guard let (datos, s, fecha) = leer(ruta, hasta: hasta, prefijo: magic.utf8.count),
                          datos == Data(magic.utf8), let archivo = candidato(ruta, s, fecha) else { continue }
                    encontrados.append(archivo)
                }
            }
        }
        return encontrados
    }

    static func analizar(_ raiz: String, procesos p: Procesos, ahora: Date = Date()) -> [Elemento] {
        let nombre = Rutas.nombre(raiz)
        let uso = EnUso.proyecto(nombre: nombre, raiz: raiz)
        let hasta = ahora.addingTimeInterval(-Escaner.esperaProyecto)
        guard p.fiable, p.abiertos.leidos, p.quienUsa(uso) == nil, p.usando(raiz + sesion) == nil,
              p.appAbierta(["OpenBot", "com.github.Electron"]) == nil,
              !raiz.split(separator: "/").contains(where: { [".openbot-build", "target", "original", "before", ".Trash"].contains(String($0)) }),
              ProgramaMaximo.proyectoValido(raiz), leer(raiz + "/package.json", hasta: hasta, prefijo: 1) != nil,
              CachesMaximo200.directorio(URL(fileURLWithPath: raiz + sesion)) else { return [] }
        return Tipo.allCases.compactMap { tipo in
            let rust = tipo == .rust
            let herramientas: Set<String> = rust ? ["cargo", "rustc", "rust-analyzer"] : ["tsx", "bun", "bunx", "npm", "npx"]
            guard p.quienUsa(.programas(nombre: nombre, ejecutables: herramientas)) == nil else { return nil }
            let archivos = rust ? intermedios(raiz, hasta: hasta) : transformaciones(raiz, hasta: hasta)
            guard let ultimo = archivos.map(\.fecha).max() else { return nil }
            return Elemento(nombre: tipo.rawValue,
                detalle: "\(Formato.numero(archivos.count)) archivos generados en las pruebas de \(nombre), sin cambios durante dos horas o más.",
                consecuencia: rust ? "Cargo recompilará las bibliotecas intermedias. Se conservan los programas finales."
                                   : "tsx volverá a transformar el código cuando se repitan las pruebas.",
                rutas: archivos.map(\.url), tamanosRutas: archivos.map(\.bytes), ultimoUso: ultimo,
                categoria: .proyectos, riesgo: .seguro, seleccionado: true,
                motivos: [.bien("hammer.fill", "Caché verificada", "Se conservan las fuentes, los informes y los respaldos.")],
                enUso: uso, dueno: nombre, nivel: .maximo,
                costes: rust ? [.recompilacion(proyecto: nombre)] : [.tiempoCPU], cambioAnalizado: ultimo)
        }
    }

    static func reconoce(_ el: Elemento) -> Bool { Tipo(rawValue: el.nombre) != nil }

    static func vigente(_ el: Elemento, procesos: Procesos, ahora: Date = Date()) -> Bool {
        let limite = min(ahora, el.creadoParaAnalisis.addingTimeInterval(Escaner.esperaProyecto))
        guard case .proyecto(_, let raiz) = el.enUso, let fecha = el.cambioAnalizado, fecha <= el.creadoParaAnalisis,
              let actual = analizar(raiz, procesos: procesos, ahora: limite).first(where: { $0.nombre == el.nombre })
        else { return false }
        return actual.rutas == el.rutas && actual.tamanosRutas == el.tamanosRutas && actual.cambioAnalizado == fecha
    }
}
