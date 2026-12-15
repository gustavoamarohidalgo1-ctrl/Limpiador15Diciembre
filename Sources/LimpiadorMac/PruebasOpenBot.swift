import Darwin
import Foundation

extension Escaner {
    func pruebasOpenBotMaximo(_ c: Contexto) -> [Elemento] {
        let proyectos = c.indice.repos.union(["Downloads", "Desktop"].flatMap {
            Rutas.hijos(Rutas.enHome($0)).map(\.path)
        })
        return proyectos.sorted().flatMap { proyecto -> [Elemento] in
            guard proyecto.hasPrefix(Rutas.home.path + "/"),
                  PruebasOpenBot.contienePruebas(proyecto + "/.openbot-build") else { return [] }
            let grupos = PruebasOpenBot.analizar(proyecto, procesos: c.procesos)
            if let nota = PruebasOpenBot.enEspera(proyecto, indice: c.indice, incluidos: grupos, procesos: c.procesos) {
                c.indice.notas.append(nota)
            }
            return grupos
        }
    }
}

/// Cada prueba puede tener su propio HOME y su propio directorio de Cargo.
/// Nunca se autoriza eliminar HOME, fixture, debug o .openbot-build completos.
enum PruebasOpenBot {
    private enum Tipo: String, CaseIterable {
        case bun = "Cachés de Bun de pruebas de OpenBot"
        case rust = "Intermedios de compilación de pruebas de OpenBot · Rust"
    }

    private struct Candidato {
        let url: URL
        let bytes: Int64
        let cambio: Date
    }

    private static func cambio(_ s: stat) -> Date {
        let t = s.st_ctimespec, m = s.st_mtimespec
        return Date(timeIntervalSince1970: max(Double(t.tv_sec) + Double(t.tv_nsec) / 1e9,
                                               Double(m.tv_sec) + Double(m.tv_nsec) / 1e9))
    }

    private static func propio(_ s: stat) -> Bool {
        s.st_uid == getuid() && s.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0
    }

    private static func directorio(_ ruta: String, hasta: Date = .distantFuture) -> Bool {
        var st = stat()
        return lstat(ruta, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR && propio(st)
            && cambio(st) <= hasta && Rutas.real(URL(fileURLWithPath: ruta)) == ruta
    }

    private static func hijos(_ ruta: String, patron: String) -> [String] {
        guard directorio(ruta), let nombres = try? FileManager.default.contentsOfDirectory(atPath: ruta),
              nombres.count <= 4_096 else { return [] }
        return nombres.filter { $0.range(of: patron, options: .regularExpression) != nil }.sorted()
    }

    private static func pruebas(_ ruta: String) -> [String] {
        hijos(ruta, patron: #"^rust-backend-[0-9]{1,5}[a-z]?\z"#)
    }

    static func contienePruebas(_ ruta: String) -> Bool {
        Rutas.nombre(ruta) == ".openbot-build" && !pruebas(ruta).isEmpty
    }

    /// Las comprobaciones se hacen sobre el descriptor, sin seguir enlaces en
    /// ningún componente ni permitir que una tubería detenga el análisis.
    private static func leer(_ ruta: String, hasta: Date, prefijo: Int = 0) -> (stat, Data)? {
        let fd = open(ruta, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        let archivo = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? archivo.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, propio(st), st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              cambio(st) <= hasta, st.st_size >= prefijo else { return nil }
        if prefijo == 0 { return (st, Data()) }
        guard let datos = try? archivo.read(upToCount: prefijo), datos.count == prefijo else { return nil }
        return (st, datos)
    }

    private static func privado(_ ruta: String, _ s: stat) -> Int64 {
        guard s.st_flags & UInt32(UF_COMPRESSED) == 0, let info = Privado.consultar(ruta) else { return 0 }
        return max(0, min(Int64(s.st_blocks) * 512, info.privado))
    }

    /// Formato de la caché de transpilación de Bun 28. El hash de la cabecera
    /// debe corresponder al nombre y las secciones deben caber en el archivo.
    private static func esPile(_ nombre: String, _ datos: Data, _ tamano: Int64) -> Bool {
        guard datos.count == 102, datos.starts(with: [28, 0, 0, 0]),
              datos[4] == 1 || datos[4] == 2, datos[5] == 3,
              nombre.utf8.count == 21, nombre.hasSuffix(".pile"),
              let hash = UInt64(nombre.dropLast(5), radix: 16) else { return false }
        func entero(_ i: Int) -> UInt64 {
            datos.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt64.self)) }
        }
        let fin = UInt64(tamano)
        return entero(22).byteSwapped == hash && entero(30) == 102
            && entero(54) >= 102 && entero(54) <= fin && entero(38) == entero(54) - 102
            && entero(62) == fin - entero(54) && entero(78) == fin && entero(86) == 0
    }

    /// Conservar el grupo entero si hay un solo archivo desconocido, enlazado
    /// o reciente. El ejecutor vuelve a inventariar la raíz antes de retirarla.
    private static func cacheBun(_ ruta: String, hasta: Date) -> Candidato? {
        var directorioInicial = stat()
        guard directorio(ruta, hasta: hasta), lstat(ruta, &directorioInicial) == 0,
              let lista = try? FileManager.default.contentsOfDirectory(atPath: ruta),
              !lista.isEmpty, lista.count <= 16_384 else { return nil }
        var bytes: Int64 = 0
        var ultimo = cambio(directorioInicial)
        for nombre in lista {
            let p = ruta + "/" + nombre
            guard nombre.hasSuffix(".pile"), let (s, datos) = leer(p, hasta: hasta, prefijo: 102),
                  esPile(nombre, datos, s.st_size) else { return nil }
            bytes += privado(p, s)
            ultimo = max(ultimo, cambio(s))
        }
        let url = URL(fileURLWithPath: ruta)
        var final = stat()
        guard bytes > 0, Seguridad.sePuedeBorrar(url), lstat(ruta, &final) == 0,
              final.st_ino == directorioInicial.st_ino, final.st_dev == directorioInicial.st_dev,
              cambio(final) == cambio(directorioInicial) else { return nil }
        return Candidato(url: url, bytes: bytes, cambio: ultimo)
    }

    /// Rust conserva también fuentes, bibliotecas finales y enlaces físicos
    /// entre perfiles. Solo se seleccionan archivos intermedios individuales.
    private static func intermedios(_ fixture: String, hasta: Date) -> [Candidato] {
        let debug = fixture + "/debug"
        let firma = Data("Signature: 8a477f597d28d172789f06886806bc55".utf8)
        guard directorio(fixture, hasta: hasta), directorio(debug, hasta: hasta),
              leer(fixture + "/CACHEDIR.TAG", hasta: hasta, prefijo: firma.count)?.1 == firma,
              leer(debug + "/.cargo-lock", hasta: hasta) != nil else { return [] }
        var resultado: [Candidato] = []
        func agregar(_ ruta: String, _ cabecera: [UInt8], machO: UInt8? = nil) {
            guard let (s, datos) = leer(ruta, hasta: hasta, prefijo: machO == nil ? cabecera.count : 16),
                  datos.starts(with: cabecera) else { return }
            if let machO, !datos.dropFirst(12).starts(with: [machO, 0, 0, 0]) { return }
            let url = URL(fileURLWithPath: ruta)
            let bytes = privado(ruta, s)
            guard bytes > 0, Seguridad.sePuedeBorrar(url) else { return }
            resultado.append(Candidato(url: url, bytes: bytes, cambio: cambio(s)))
        }
        // Los archivos .d de rustc identifican la salida mediante su ruta
        // completa. No ejecutar nada del proyecto para comprobar la firma.
        func dependencia(_ ruta: String) -> Bool {
            let objetivo = Data((ruta + ": ").utf8)
            return leer(ruta, hasta: hasta, prefijo: objetivo.count)?.1 == objetivo
        }
        func bibliotecas(_ dir: String, _ base: String) {
            agregar(dir + "/lib" + base + ".rlib", Array("!<arch>\n".utf8))
            agregar(dir + "/lib" + base + ".rmeta", Array("rust".utf8))
        }
        // En versiones de Cargo con deps y .fingerprint separados, exigir
        // que la huella corresponda al mismo paquete y a la misma compilación.
        let deps = debug + "/deps", firmas = debug + "/.fingerprint"
        if directorio(deps, hasta: hasta) {
            for id in hijos(firmas, patron: #"^[a-zA-Z0-9_][a-zA-Z0-9_-]*-[0-9a-f]{16}\z"#) {
                let base = id.dropLast(17).replacingOccurrences(of: "-", with: "_") + String(id.suffix(17))
                guard leer(firmas + "/" + id + "/invoked.timestamp", hasta: hasta) != nil,
                      dependencia(deps + "/" + base + ".d") else { continue }
                bibliotecas(deps, base)
            }
        }
        let incremental = debug + "/incremental"
        for paquete in hijos(incremental, patron: #"^[a-zA-Z0-9_]+-[a-z0-9]{13}\z"#) {
            let raiz = incremental + "/" + paquete
            for sesion in hijos(raiz, patron: #"^s-[a-z0-9]{10}-[a-z0-9]{7}-[a-z0-9]{25}\z"#) {
                let carpeta = raiz + "/" + sesion
                guard directorio(carpeta, hasta: hasta) else { continue }
                for nombre in ["dep-graph.bin", "query-cache.bin", "work-products.bin"] {
                    agregar(carpeta + "/" + nombre, Array("RSIC".utf8))
                }
            }
        }
        let build = debug + "/build"
        for paquete in hijos(build, patron: #"^[A-Za-z0-9_][A-Za-z0-9_-]*\z"#) {
            let raiz = build + "/" + paquete
            for hash in hijos(raiz, patron: #"^[a-f0-9]{16}\z"#) {
                let carpeta = raiz + "/" + hash, salida = carpeta + "/out"
                guard directorio(salida, hasta: hasta),
                      leer(carpeta + "/fingerprint/invoked.timestamp", hasta: hasta) != nil else { continue }
                let crate = paquete.replacingOccurrences(of: "-", with: "_")
                let base = crate + "-" + hash
                if dependencia(salida + "/" + base + ".d") {
                    bibliotecas(salida, base)
                    let patron = "^" + base + "\\." + crate + #"\.[0-9a-f]{16}-cgu\.[0-9]+\.rcgu\.o\z"#
                    for objeto in hijos(salida, patron: patron) {
                        agregar(salida + "/" + objeto, [0xcf, 0xfa, 0xed, 0xfe], machO: 1)
                    }
                }
                if dependencia(salida + "/" + crate + ".d") {
                    let patron = "^" + crate + #"\.[a-z0-9]{25}\.[a-z0-9]{7}\.rcgu\.o\z"#
                    for objeto in hijos(salida, patron: patron) {
                        agregar(salida + "/" + objeto, [0xcf, 0xfa, 0xed, 0xfe], machO: 1)
                    }
                }
                if dependencia(salida + "/build_script_build.d") {
                    agregar(salida + "/build_script_build", [0xcf, 0xfa, 0xed, 0xfe], machO: 2)
                }
            }
        }
        return resultado
    }

    private static func proyectoValido(_ proyecto: String, marcador: String, hasta: Date) -> Bool {
        guard directorio(proyecto), !Evaluador.pareceRespaldo(proyecto),
              let (s, _) = leer(proyecto + "/package.json", hasta: hasta), s.st_size > 0, s.st_size <= 2_000_000,
              let (_, datos) = leer(proyecto + "/package.json", hasta: hasta, prefijo: Int(s.st_size)),
              let json = (try? JSONSerialization.jsonObject(with: datos)) as? [String: Any],
              json["name"] as? String == "openbot" else { return false }
        return leer(proyecto + marcador, hasta: hasta, prefijo: 1) != nil
    }

    /// Las pruebas e2e crean un HOME anidado. Los proveedores usan la sesión
    /// misma o un work.<id> como HOME. Solo se retira la caché de Bun validada.
    private static func rutasBun(en ruta: String) -> [String] {
        var casas = hijos(ruta, patron: #"^(proc|e2e)\.[a-zA-Z0-9]{6}\z"#).map { ruta + "/" + $0 + "/home" }
        let proveedores = ruta + "/providers"
        for sesion in hijos(proveedores, patron: #"^(pi|driver|claude|comparison|events)\.[a-zA-Z0-9]{6}\z"#) {
            casas.append(proveedores + "/" + sesion)
        }
        for grupo in ["tools", "notification", "last", "end", "misc"] {
            let carpeta = proveedores + "/" + grupo
            for sesion in hijos(carpeta, patron: #"^work\.[a-zA-Z0-9]{6}\z"#) {
                casas.append(carpeta + "/" + sesion)
            }
        }
        return casas.map { $0 + "/Library/Caches/bun/@t@" }
    }

    static let tituloEspera = "En espera · Pruebas de Bun de OpenBot"

    /// Mostrar ocupación, sin acreditar ahorro por sesiones que aún no se pueden verificar.
    static func enEspera(_ proyecto: String, indice: Indice, incluidos: [Elemento], procesos: Procesos,
                         ahora: Date = Date()) -> NotaGrande? {
        guard proyectoValido(proyecto, marcador: "/bun.lock", hasta: ahora) else { return nil }
        let base = proyecto + "/.openbot-build"
        let ofrecidas = Set(incluidos.flatMap { $0.rutas.map(\.path) })
        let activo = procesos.quienUsa(.proyecto(nombre: Rutas.nombre(proyecto), raiz: proyecto)) != nil
        let limite = Int(ahora.timeIntervalSince1970 - Escaner.esperaProyecto)
        var bytes: Int64 = 0
        var cantidad = 0
        for prueba in pruebas(base) {
            for ruta in rutasBun(en: base + "/" + prueba) where !ofrecidas.contains(ruta) {
                guard let info = indice.info(ruta), activo || info.masReciente > limite, info.bytes > 0 else { continue }
                bytes += info.bytes
                cantidad += 1
            }
        }
        guard bytes >= 1_000_000 else { return nil }
        return NotaGrande(categoria: .proyectos, titulo: tituloEspera,
                          texto: "\(cantidad) cachés en \(Rutas.nombre(proyecto)). Vuelve a analizar cuando el proyecto esté cerrado y las pruebas lleven dos horas sin cambios.",
                          ruta: base, bytes: bytes)
    }

    private static func candidatos(_ tipo: Tipo, proyecto: String, hasta: Date) -> [Candidato] {
        let base = proyecto + "/.openbot-build"
        let marcador = tipo == .bun ? "/bun.lock" : "/native/Cargo.toml"
        guard proyectoValido(proyecto, marcador: marcador, hasta: hasta) else { return [] }
        var r = [Candidato]()
        for prueba in pruebas(base) {
            let ruta = base + "/" + prueba
            guard directorio(ruta) else { continue }
            switch tipo {
            case .bun:
                r += rutasBun(en: ruta).compactMap { cacheBun($0, hasta: hasta) }
            case .rust:
                r += intermedios(ruta + "/fixture", hasta: hasta)
            }
        }
        return r
    }

    static func analizar(_ proyecto: String, procesos: Procesos, ahora: Date = Date()) -> [Elemento] {
        let nombre = Rutas.nombre(proyecto)
        let uso = EnUso.proyecto(nombre: nombre, raiz: proyecto)
        guard procesos.fiable, procesos.quienUsa(uso) == nil else { return [] }
        return Tipo.allCases.compactMap { tipo in
            let encontrados = candidatos(tipo, proyecto: proyecto, hasta: ahora.addingTimeInterval(-Escaner.esperaProyecto))
            guard let ultimo = encontrados.map(\.cambio).max() else { return nil }
            return Elemento(nombre: tipo.rawValue,
                detalle: "Pruebas de \(nombre) sin cambios en los archivos seleccionados durante dos horas o más.",
                consecuencia: tipo == .bun ? "Bun volverá a generar la caché de transpilación al ejecutar las pruebas."
                    : "Cargo volverá a generar los intermedios de las pruebas. Se conservan las bibliotecas finales.",
                rutas: encontrados.map(\.url), tamanosRutas: encontrados.map(\.bytes), ultimoUso: ultimo,
                categoria: .proyectos, riesgo: .seguro, seleccionado: true,
                motivos: [.bien("hammer.fill", "Pruebas de OpenBot", "Se conservan el proyecto, los perfiles y sus bases de datos.")],
                enUso: uso, dueno: nombre, nivel: .maximo,
                costes: tipo == .bun ? [.tiempoCPU] : [.recompilacion(proyecto: nombre)], cambioAnalizado: ultimo)
        }
    }

    static let informes = "informes JSON de pruebas de OpenBot"

    static func compresionInformes(_ proyecto: String, hasta: Date) -> Compresion? {
        let base = proyecto + "/.openbot-build"
        guard contienePruebas(base), proyectoValido(proyecto, marcador: "/native/Cargo.toml", hasta: hasta) else { return nil }
        return Compresion(raices: [base], minDias: Escaner.esperaProyecto / 86_400, extensiones: ["json"])
    }

    /// Solo informes grandes en las ramas observadas. Los perfiles, las fuentes
    /// originales y los datos de ejecución de los proveedores quedan fuera.
    static func esInforme(_ ruta: String, estado: Compresor.EstadoArchivo, proyecto: String, hasta: Date) -> Bool {
        let prefijo = proyecto + "/.openbot-build/"
        guard estado.tamano >= 65_536, ruta.hasPrefix(prefijo), ruta.hasSuffix(".json") else { return false }
        let partes = ruta.dropFirst(prefijo.count).split(separator: "/", omittingEmptySubsequences: false)
        guard partes.count >= 2, partes[0].range(of: #"^rust-backend-[0-9]{1,5}[a-z]?\z"#, options: .regularExpression) != nil,
              partes.count == 2 || ["agent", "domain", "ops"].contains(partes[1]),
              partes.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && $0 != "node_modules" && !Seguridad.nombreProtegido(String($0)) }),
              let (st, bytes) = leer(ruta, hasta: hasta, prefijo: 256),
              Compresor.EstadoArchivo(st).sinCambios(desde: estado),
              let inicio = bytes.first(where: { ![9, 10, 13, 32].contains($0) }) else { return false }
        return inicio == 0x5B || inicio == 0x7B   // array u objeto
    }

    static func esGrupo(_ el: Elemento) -> Bool {
        Tipo(rawValue: el.nombre) != nil || el.nombre == "Comprimir " + informes
    }

    static func permite(_ el: Elemento, maximo: Bool, procesos: Procesos, ahora: Date = Date()) -> Bool {
        guard esGrupo(el) else { return true }
        guard maximo, el.marcable, el.nivel == .maximo, el.riesgo == .seguro,
              case .proyecto(_, let proyecto) = el.enUso, procesos.fiable, procesos.quienUsa(el) == nil else { return false }
        let hasta = min(el.creadoParaAnalisis, ahora.addingTimeInterval(-Escaner.esperaProyecto))
        if el.nombre == "Comprimir " + informes {
            guard let comp = compresionInformes(proyecto, hasta: hasta), el.accion == .comprimir(comp),
                  el.rutas.map(\.path) == comp.raices, let prevision = el.prevision,
                  !prevision.archivos.isEmpty else { return false }
            return prevision.archivos.allSatisfy { archivo in
                guard let estado = archivo.estado else { return false }
                return esInforme(archivo.ruta, estado: estado, proyecto: proyecto, hasta: hasta)
            }
        }
        guard let tipo = Tipo(rawValue: el.nombre), el.accion == .borrar,
              let limite = el.cambioAnalizado, !el.rutas.isEmpty, el.rutas.count == el.tamanosRutas.count else { return false }
        let actuales = candidatos(tipo, proyecto: proyecto, hasta: hasta)
        var porRuta = [String: Candidato]()
        for actual in actuales {
            guard porRuta.updateValue(actual, forKey: actual.url.path) == nil else { return false }
        }
        for (i, url) in el.rutas.enumerated() {
            guard let actual = porRuta.removeValue(forKey: url.path),
                  actual.bytes == el.tamanosRutas[i], actual.cambio <= limite else { return false }
        }
        return true
    }
}
