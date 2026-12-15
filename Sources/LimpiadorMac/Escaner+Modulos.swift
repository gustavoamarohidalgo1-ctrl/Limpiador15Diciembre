import Darwin
import Foundation

extension Escaner {
    /// Alternativa a la regla de la carpeta completa mientras siga reciente.
    func modulosClangQuietos(en raiz: URL, procesos: Procesos) -> [Elemento] {
        guard let el = ModulosClang.analizar(raiz, procesos: procesos) else { return [] }
        return [el]
    }
}

/// Clang separa los módulos por configuración en directorios con hash. Swift
/// también escribe módulos con hash directamente en ModuleCache. Nunca se
/// entrega una carpeta al borrado, ni se amplía el lote al comprobarlo.
enum ModulosClang {
    private static let herramientas: Set<String> = [
        "clang", "clang++", "clangd", "clang-scan-deps", "swift", "swiftc", "swift-driver",
        "swift-frontend", "swift-build", "swift-package", "swift-test", "swift-run", "swiftpm",
        "xcode", "xcodebuild", "xcbuildservice", "swiftbuildservice", "sourcekitservice",
        "sourcekit-lsp", "sourcekitd", "llbuild", "ninja", "make", "cmake", "cargo", "rustc"
    ]
    private static let uso = EnUso.programas(nombre: "Compilación de módulos de Clang y Swift",
                                             ejecutables: herramientas)
    private static let horas = 2.0
    private static let nombre = "Módulos inactivos de Clang y Swift"
    private static let contenedores = ["ModuleCache", "ModuleCache.noindex"]
    private static let patronGrupo = #"^[A-Z0-9]{10,13}\z"#
    private static let patronModulo = #"^[A-Za-z_][A-Za-z0-9_]*-[A-Z0-9]{10,13}\.(pcm|swiftmodule)\z"#

    static func esGrupo(_ el: Elemento) -> Bool { el.enUso == uso || el.nombre == nombre }

    private static func cambio(_ st: stat) -> Date {
        func instante(_ t: timespec) -> Double { Double(t.tv_sec) + Double(t.tv_nsec) / 1_000_000_000 }
        return Date(timeIntervalSince1970: max(instante(st.st_mtimespec), instante(st.st_ctimespec)))
    }

    private static func directorio(_ u: URL, dispositivo: dev_t? = nil) -> stat? {
        var st = stat()
        guard lstat(u.path, &st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFDIR,
              dispositivo == nil || dispositivo == st.st_dev, Rutas.real(u) == u.path else { return nil }
        return st
    }

    /// Rechazar archivos con extensión de módulo cuyo contenido no corresponde
    /// a Swift, a Clang serializado o a un objeto Mach-O con el AST de Clang.
    private static func modulo(_ u: URL, dispositivo: dev_t, hasta: Date) -> Date? {
        var original = stat()
        guard u.lastPathComponent.range(of: patronModulo, options: .regularExpression) != nil,
              lstat(u.path, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
              original.st_uid == getuid(), original.st_dev == dispositivo, original.st_nlink == 1,
              original.st_flags & UInt32(SF_DATALESS) == 0, cambio(original) <= hasta else { return nil }
        let fd = open(u.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        let archivo = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? archivo.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_ino == original.st_ino,
              st.st_mode & S_IFMT == S_IFREG, st.st_dev == dispositivo,
              st.st_uid == getuid(), st.st_nlink == 1, st.st_blocks > 0, st.st_size >= 512,
              st.st_flags & UInt32(SF_DATALESS) == 0, cambio(st) <= hasta,
              let datos = try? archivo.read(upToCount: 4096), datos.count >= 512 else { return nil }
        if u.pathExtension == "swiftmodule" {
            guard datos.starts(with: [0xe2, 0x9c, 0xa8, 0x0e]) else { return nil }
        } else {
            let clang = Data("CPCH".utf8)
            let objeto = datos.starts(with: [0xcf, 0xfa, 0xed, 0xfe]) && datos[12..<16] == Data([1, 0, 0, 0])
                && datos.range(of: Data("__clangast\0".utf8)) != nil && datos.range(of: clang) != nil
            guard datos.starts(with: clang) || objeto else { return nil }
        }
        return cambio(st)
    }

    private static func entradas(_ raiz: URL) -> [String]? {
        guard let entradas = try? FileManager.default.contentsOfDirectory(atPath: raiz.path),
              entradas.count <= 10_000, !entradas.contains(where: {
                  let n = $0.lowercased()
                  return n.contains(".lock") || n == "lock" || n.hasSuffix(".tmp")
              }) else { return nil }
        return entradas
    }

    static func analizar(_ raiz: URL, procesos p: Procesos, ahora: Date = Date(),
                         cache: String? = Rutas.temporalesDelSistema.first { $0.hasSuffix("/C") }) -> Elemento? {
        guard let cache, raiz.deletingLastPathComponent().path == cache,
              ["clang", "org.llvm.clang", "org.llvm.clang." + NSUserName()].contains(raiz.lastPathComponent),
              p.fiable, !p.gradleCompilando, p.quienUsa(uso) == nil, p.usando(raiz.path) == nil,
              !p.lineas.contains(where: { linea in
                  guard let inicio = linea.split(separator: " ", maxSplits: 1).first else { return false }
                  return herramientas.contains(Rutas.nombre(String(inicio)).lowercased())
              }),
              let base = directorio(URL(fileURLWithPath: cache)),
              directorio(raiz, dispositivo: base.st_dev) != nil, let hijos = entradas(raiz) else { return nil }
        let hasta = ahora.addingTimeInterval(-horas * 3600)
        var archivos = [URL: Date]()
        var restantes = 20_000
        for contenedor in contenedores where hijos.contains(contenedor) {
            let carpeta = raiz.appendingPathComponent(contenedor)
            guard directorio(carpeta, dispositivo: base.st_dev) != nil,
                  let grupos = entradas(carpeta) else { return nil }
            restantes -= grupos.count
            guard restantes >= 0 else { return nil }
            for n in grupos {
                let u = carpeta.appendingPathComponent(n)
                if n.hasSuffix(".swiftmodule") {
                    if let fecha = modulo(u, dispositivo: base.st_dev, hasta: hasta) { archivos[u] = fecha }
                    continue
                }
                guard n.range(of: patronGrupo, options: .regularExpression) != nil,
                      let st = directorio(u, dispositivo: base.st_dev), cambio(st) <= hasta,
                      let lista = entradas(u), !lista.isEmpty else { continue }
                restantes -= lista.count
                guard restantes >= 0 else { return nil }
                // Una entrada desconocida, reciente o enlazada excluye el grupo entero.
                var grupo = [URL: Date]()
                for archivo in lista {
                    let ruta = u.appendingPathComponent(archivo)
                    guard let fecha = modulo(ruta, dispositivo: base.st_dev, hasta: hasta) else { break }
                    grupo[ruta] = fecha
                }
                if grupo.count == lista.count { archivos.merge(grupo, uniquingKeysWith: max) }
            }
        }
        guard let ultimo = archivos.values.max() else { return nil }
        return Elemento(nombre: nombre,
            detalle: "Módulos compilados con identificador y formato reconocidos, sin cambios durante al menos dos horas.",
            consecuencia: "Clang o Swift volverán a compilarlos cuando se necesiten. La siguiente compilación puede tardar más.",
            rutas: archivos.keys.sorted { $0.path < $1.path }, categoria: .sistema, riesgo: .seguro, seleccionado: true,
            motivos: [.bien("hammer.fill", "Se recompilan", "Se conservan los módulos recientes y las carpetas con archivos desconocidos.")],
            enUso: uso, dueno: "Clang y Swift", nivel: .maximo, costes: [.recompilacion(proyecto: "tus proyectos de Xcode, Swift o C")],
            cambioAnalizado: ultimo, horasQuieto: horas)
    }

    static func sigueValido(_ el: Elemento, procesos: Procesos, ahora: Date = Date(),
                            cache: String? = Rutas.temporalesDelSistema.first { $0.hasSuffix("/C") }) -> Bool {
        guard esGrupo(el) else { return true }
        guard let cache, el.enUso == uso, el.horasQuieto == horas, let ultimo = el.cambioAnalizado,
              let primera = el.rutas.first, primera.path.hasPrefix(cache + "/"),
              let nombreRaiz = primera.path.dropFirst(cache.count + 1).split(separator: "/").first else { return false }
        let raiz = URL(fileURLWithPath: cache).appendingPathComponent(String(nombreRaiz))
        guard let actual = analizar(raiz, procesos: procesos, ahora: ahora, cache: cache),
              let fecha = actual.cambioAnalizado, fecha <= ultimo else { return false }
        return Set(el.rutas).isSubset(of: Set(actual.rutas))
    }
}
