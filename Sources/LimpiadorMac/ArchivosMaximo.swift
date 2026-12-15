import Darwin
import Foundation

/// Resultados que se ofrecen por directorio completo, separados de las cachés regenerables.
enum ArchivosMaximo {
    static let nombreCache = "Caché de compilación de OpenCode"
    private static let consola = "Salidas de comandos de OpenCode"
    private static let repeticion = "Base de pruebas de reproducción de OpenBot"
    private static let bajoCache = "Library/Application Support/ai.opencode.desktop/compile-cache"
    private static let bajoConsola = ".local/share/opencode/shell"
    private static let bajoProyecto = ".openbot-build/replay-e2e-measure/out/db-root"
    static let tituloPostgres = "PostgreSQL de pruebas de SIGA"

    static func reconoce(_ el: Elemento) -> Bool {
        el.nombre == nombreCache || el.nombre == consola || el.nombre == repeticion
    }

    static func esResultado(_ el: Elemento) -> Bool {
        el.nombre == consola || el.nombre == repeticion || OptimizacionSIGA.esPaqueteMaven(el)
    }

    static func opcional(_ el: Elemento) -> Bool {
        esResultado(el) && el.accion == .borrar && el.riesgo == .revisar &&
        !el.marcable && !el.abiertoAhora && !el.desmarcadoAMano &&
        !el.motivos.contains { $0.nivel == .peligro }
    }

    private static func fecha(_ st: stat) -> Date {
        let m = st.st_mtimespec, c = st.st_ctimespec
        return Date(timeIntervalSince1970: max(Double(m.tv_sec) + Double(m.tv_nsec) / 1e9,
                                               Double(c.tv_sec) + Double(c.tv_nsec) / 1e9))
    }

    private static func directorio(_ ruta: String) -> stat? {
        var s = stat()
        guard lstat(ruta, &s) == 0, s.st_mode & S_IFMT == S_IFDIR, s.st_uid == getuid(),
              Rutas.real(URL(fileURLWithPath: ruta)) == ruta else { return nil }
        return s
    }

    private static func hijos(_ ruta: String, patron: String) -> [String] {
        guard directorio(ruta) != nil, let lista = try? FileManager.default.contentsOfDirectory(atPath: ruta),
              lista.count <= 4096 else { return [] }
        return lista.filter { $0.range(of: patron, options: .regularExpression) != nil }
            .sorted().map { ruta + "/" + $0 }
    }

    private static func cabecera(_ ruta: String, prefijo: [UInt8]) -> Bool {
        let fd = open(ruta, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: prefijo.count)
        return read(fd, &bytes, prefijo.count) == prefijo.count && bytes == prefijo
    }

    /// Solo carpetas planas de estructura conocida. Una entrada ajena invalida la raíz.
    private static func grupo(_ nombre: String, ruta: String, uso: EnUso, hasta: Date) -> Elemento? {
        let url = URL(fileURLWithPath: ruta)
        guard let inicial = directorio(ruta), Seguridad.sePuedeBorrar(url), fecha(inicial) <= hasta,
              let lista = try? FileManager.default.contentsOfDirectory(atPath: ruta),
              !lista.isEmpty, lista.count <= 50_000 else { return nil }
        let esCache = nombre == nombreCache
        let patron: String
        let descripcion: String
        switch nombre {
        case nombreCache:
            patron = #"^[a-f0-9]{8}\z"#
            descripcion = "OpenCode volverá a compilar estos módulos al usarlos."
        case consola:
            patron = #"^sh_[A-Za-z0-9]{12,80}\.out\z"#
            descripcion = "Los registros de salida de tus comandos pasarán a la Papelera."
        case repeticion:
            guard lista.contains("openbot.db") else { return nil }
            patron = #"^openbot\.db(?:-wal|-shm)?\z"#
            descripcion = "La base completa y sus diarios pasarán a la Papelera. Se perderá el acceso local a los resultados."
        default: return nil
        }
        let expresion = try? NSRegularExpression(pattern: patron)
        var ultimo = fecha(inicial)
        var bytes: Int64 = 0
        for n in lista {
            var st = stat()
            let p = ruta + "/" + n
            guard expresion?.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil,
                  lstat(p, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
                  st.st_uid == getuid(), st.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
                  fecha(st) <= hasta else { return nil }
            if esCache && !cabecera(p, prefijo: [0xb2, 0xdb, 0xdf, 0x8a]) { return nil }
            if n == "openbot.db" && !cabecera(p, prefijo: Array("SQLite format 3\0".utf8)) { return nil }
            ultimo = max(ultimo, fecha(st))
            bytes += Int64(st.st_blocks) * 512
        }
        guard bytes > 0, let final = directorio(ruta), inicial.st_ino == final.st_ino,
              inicial.st_dev == final.st_dev, fecha(inicial) == fecha(final) else { return nil }
        return Elemento(nombre: nombre, detalle: "\(Formato.numero(lista.count)) archivos en \(Formato.rutaCorta(ruta)).",
                        consecuencia: descripcion, rutas: [url], tamanosRutas: [bytes], ultimoUso: ultimo,
                        categoria: esCache ? .cachesApps : .proyectos, riesgo: esCache ? .seguro : .revisar,
                        seleccionado: esCache, motivos: [.info("folder", esCache ? "Caché de Node" : "Resultados locales", descripcion)],
                        enUso: uso, dueno: nombre == repeticion ? "OpenBot" : "OpenCode",
                        nivel: esCache ? .maximo : .nunca, costes: esCache ? [.tiempoCPU] : [], cambioAnalizado: ultimo)
    }

    private static let version = #"^v[0-9]+\.[0-9]+\.[0-9]+-(?:arm64|x64)-[a-f0-9]{8}-[0-9]+\z"#
    private static let id = #"^[0-9a-f]{40}\z"#
    private static let openCode = EnUso.app(nombre: "OpenCode", claves: ["ai.opencode.desktop", "OpenCode", "opencode"])

    static func cacheOpenCode(casa: URL = Rutas.home, ahora: Date = Date()) -> [Elemento] {
        let base = casa.appendingPathComponent(bajoCache).path
        return hijos(base, patron: version).compactMap {
            grupo(nombreCache, ruta: $0, uso: openCode, hasta: ahora.addingTimeInterval(-Escaner.esperaProyecto))
        }
    }

    static func resultados(casa: URL = Rutas.home, ahora: Date = Date()) -> [Elemento] {
        let hasta = ahora.addingTimeInterval(-Escaner.esperaProyecto)
        var r = hijos(casa.appendingPathComponent(bajoConsola).path, patron: id).compactMap {
            grupo(consola, ruta: $0, uso: openCode, hasta: hasta)
        }
        for lugar in ["Downloads", "Desktop"] {
            let proyectos = hijos(casa.appendingPathComponent(lugar).path, patron: #"^openbot(?:-[A-Za-z0-9_-]+)?\z"#)
            for proyecto in proyectos where !Evaluador.pareceRespaldo(proyecto) {
                guard directorio(proyecto) != nil, Rutas.existe(proyecto + "/package.json"),
                      let el = grupo(repeticion, ruta: proyecto + "/" + bajoProyecto,
                                     uso: .proyecto(nombre: Rutas.nombre(proyecto), raiz: proyecto), hasta: hasta)
                else { continue }
                r.append(el)
            }
        }
        return r
    }

    static func vigente(_ el: Elemento, maximo: Bool, procesos: Procesos,
                        casa: URL = Rutas.home, ahora: Date = Date()) -> Bool {
        guard maximo, procesos.fiable, procesos.quienUsa(el) == nil, el.accion == .borrar,
              el.rutas.count == 1, let ruta = el.rutas.first?.path,
              let limite = el.cambioAnalizado, limite <= el.creadoParaAnalisis else { return false }
        let uso: EnUso
        switch el.nombre {
        case nombreCache, consola:
            let cache = el.nombre == nombreCache
            guard Rutas.padre(ruta) == casa.appendingPathComponent(cache ? bajoCache : bajoConsola).path,
                  Rutas.nombre(ruta).range(of: cache ? version : id, options: .regularExpression) != nil,
                  cache ? (el.marcable && el.nivel == .maximo && el.riesgo == .seguro) : opcional(el)
            else { return false }
            uso = openCode
        case repeticion:
            guard opcional(el), case .proyecto(let nombre, let base) = el.enUso,
                  nombre == Rutas.nombre(base), nombre.range(of: #"^openbot(?:-[A-Za-z0-9_-]+)?\z"#, options: .regularExpression) != nil,
                  ["Downloads", "Desktop"].contains(where: { casa.appendingPathComponent($0).path == Rutas.padre(base) }),
                  ruta == base + "/" + bajoProyecto, Rutas.existe(base + "/package.json") else { return false }
            uso = .proyecto(nombre: nombre, raiz: base)
        default: return false
        }
        guard uso == el.enUso,
              let actual = grupo(el.nombre, ruta: ruta, uso: uso,
                                 hasta: min(limite, ahora.addingTimeInterval(-Escaner.esperaProyecto))) else { return false }
        return actual.cambioAnalizado == limite && actual.tamanosRutas == el.tamanosRutas
    }

    /// Los clústeres de datos se muestran para inspección, fuera de las reglas de borrado.
    static func basesSIGA(_ indice: Indice) -> [NotaGrande] {
        var notas = [NotaGrande]()
        for raiz in indice.tmp where OptimizacionSIGA.reservada(raiz) {
            let candidatas = [raiz + "/data", raiz + "/pg"] +
                hijos(raiz, patron: #"^runtime\.[a-zA-Z0-9]{6,16}\z"#).map { $0 + "/pg" }
            for p in candidatas where directorio(p) != nil {
                guard Rutas.existe(p + "/PG_VERSION"), directorio(p + "/base") != nil,
                      directorio(p + "/pg_wal") != nil else { continue }
                let bytes = indice.bytes(de: URL(fileURLWithPath: p))
                notas.append(.init(categoria: .sistema, titulo: tituloPostgres,
                                   texto: "Contiene bases de datos completas. Revisa la sesión en Finder.",
                                   ruta: p, bytes: bytes))
            }
        }
        return notas
    }
}
