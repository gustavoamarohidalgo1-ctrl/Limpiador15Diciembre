import Darwin
import Foundation

/// Un navegador puede escribir el índice al salir y dejar obsoleta la selección de
/// la carpeta completa. Antes de pedir el cierre se registra el subconjunto exacto
/// de entradas de caché que aún se podrían retirar. Nunca se incorporan rutas al salir.
struct CacheTrasCierre {
    private struct Marca: Equatable {
        let inodo: ino_t
        let dispositivo: dev_t
        let tamano: off_t
        let bloques: Int64
        let cambio: TimeInterval
        let modificacion: TimeInterval

        init(_ st: stat) {
            inodo = st.st_ino
            dispositivo = st.st_dev
            tamano = st.st_size
            bloques = Int64(st.st_blocks) * 512
            cambio = Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1e9
            modificacion = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
        }
    }

    private struct Grupo {
        let carpeta: URL
        let padres: [ino_t]
        let archivos: [String: Marca]
    }

    private let id: UUID
    private let bundleID: String
    private let raiz: URL
    private let autorizadas: [String]
    private let base: URL
    private let grupos: [Grupo]
    private static let limite = 30_000
    private static let horas = 0.5

    private static func admisible(_ el: Elemento) -> Bool {
        guard case .app = el.enUso else { return false }
        return el.categoria == .cachesApps && el.accion == .borrar && el.riesgo == .seguro
            && el.marcable && !el.desmarcadoAMano && el.soloAvisosDeUso && !el.soloEnConjuntoAPFS
            && (1...2).contains(el.rutas.count) && el.copiasExigidas.isEmpty && el.horasQuieto == nil
            && el.imagenMontada == nil && el.tamanoFijo == nil && el.bytesLiberables > 0
    }

    /// Los únicos directorios permitidos son las tres cachés de disco de la
    /// instalación estable. El perfil real, bajo Application Support, no se visita.
    private static func padres(_ u: URL, en base: URL, hasta fecha: Date) -> [ino_t]? {
        guard u.path.hasPrefix(base.path + "/"), Rutas.real(u) == u.path else { return nil }
        var actual = u
        var inodos: [ino_t] = []
        var disco: dev_t?
        while actual.path == base.path || actual.path.hasPrefix(base.path + "/") {
            var s = stat()
            guard lstat(actual.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR, s.st_uid == getuid(),
                  disco == nil || disco == s.st_dev, s.st_mode & 0o022 == 0,
                  Double(s.st_birthtimespec.tv_sec) <= fecha.timeIntervalSince1970 else { return nil }
            disco = s.st_dev
            inodos.append(s.st_ino)
            if actual.path == base.path { return inodos }
            actual.deleteLastPathComponent()
        }
        return nil
    }

    private static func valido(_ st: stat) -> Bool {
        st.st_mode & S_IFMT == S_IFREG && st.st_uid == getuid() && st.st_nlink == 1
            && st.st_flags & (UInt32(SF_DATALESS) | UInt32(UF_COMPRESSED)) == 0
            && st.st_size >= 48 && st.st_blocks > 0
    }

    /// Solo la entrada simple sin flujos auxiliares o dispersos. No leer la
    /// clave de la caché, la URL ni el contenido. La cabecera ocupa 24 bytes.
    private static func entrada(_ u: URL, marca: Marca) -> Bool {
        let fd = open(u.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, valido(st), marca == Marca(st) else { return false }
        var inicio = [UInt8](repeating: 0, count: 16)
        guard read(fd, &inicio, 16) == 16,
              inicio.starts(with: [0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc, 5, 0, 0, 0])
        else { return false }
        let longitud = inicio[12...].reversed().reduce(Int64(0)) { $0 * 256 + Int64($1) }
        return (1...65_536).contains(longitud) && longitud <= st.st_size - 24
    }

    private static func nombres(_ carpeta: URL) -> Set<String>? {
        guard let nombres = try? FileManager.default.contentsOfDirectory(atPath: carpeta.path),
              nombres.count <= limite, !nombres.contains(where: { $0.lowercased().contains("lock") }) else { return nil }
        return Set(nombres)
    }

    private static func simple(_ n: String, entre nombres: Set<String>) -> Bool {
        guard n.utf8.count == 18, n.hasSuffix("_0"), n.utf8.prefix(16).allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { return false }
        let prefijo = String(n.dropLast())
        return !nombres.contains(prefijo + "1") && !nombres.contains(prefijo + "s")
    }

    static func preparar(_ lista: [Elemento], bundleID: String, base: URL = Rutas.enHome("Library/Caches"),
                         cancelado: () -> Bool = { false }) -> CacheTrasCierre? {
        let raiz: URL
        let predeterminada: URL
        switch bundleID.lowercased() {
        case "com.brave.browser":
            raiz = base.appendingPathComponent("BraveSoftware")
            predeterminada = raiz.appendingPathComponent("Brave-Browser/Default")
        case "com.openai.codex":
            raiz = base.appendingPathComponent("Codex")
            predeterminada = raiz.appendingPathComponent("Default")
        default: return nil
        }
        let permitidas = Set(["Cache", "Code Cache"].map { predeterminada.appendingPathComponent($0).path })
        guard let el = lista.first(where: { elemento in
            guard admisible(elemento) else { return false }
            if elemento.rutas.map(\.path) == [raiz.path] { return true }
            let elegidas = Set(elemento.rutas.map(\.path))
            return bundleID.lowercased() == "com.brave.browser" && elegidas.count == elemento.rutas.count
                && elegidas.isSubset(of: permitidas)
        }), el.rutas.allSatisfy({ Seguridad.sePuedeBorrar($0) }), !cancelado() else { return nil }
        let autorizadas = el.rutas.map(\.path)
        var grupos: [Grupo] = []
        var vistos = 0
        for sufijo in ["Cache/Cache_Data", "Code Cache/js", "Code Cache/wasm"] {
            let carpeta = predeterminada.appendingPathComponent(sufijo)
            guard autorizadas.contains(where: { carpeta.path.hasPrefix($0 + "/") }),
                  let cadena = padres(carpeta, en: base, hasta: el.creadoParaAnalisis),
                  let nombres = nombres(carpeta) else { continue }
            vistos += nombres.count
            guard vistos <= limite else { return nil }
            var archivos: [String: Marca] = [:]
            for n in nombres where simple(n, entre: nombres) {
                if cancelado() { return nil }
                let ruta = carpeta.appendingPathComponent(n, isDirectory: false)
                var st = stat()
                guard lstat(ruta.path, &st) == 0, valido(st) else { continue }
                let marca = Marca(st)
                guard max(marca.cambio, marca.modificacion) <= el.creadoParaAnalisis.timeIntervalSince1970 else { continue }
                if let hasta = el.cambioAnalizado, marca.modificacion.rounded(.down) > hasta.timeIntervalSince1970 { continue }
                archivos[n] = marca
            }
            if !archivos.isEmpty { grupos.append(Grupo(carpeta: carpeta, padres: cadena, archivos: archivos)) }
        }
        guard !grupos.isEmpty else { return nil }
        return Self(id: el.id, bundleID: bundleID.lowercased(), raiz: raiz, autorizadas: autorizadas, base: base, grupos: grupos)
    }

    /// Conservar la selección original si sigue siendo válida. Ante un cambio,
    /// reducirla a archivos previos de la misma carpeta sin extender su fecha.
    func ajustar(_ el: Elemento, procesos: Procesos, ahora: Date = Date(),
                 cancelado: () -> Bool = { false }) -> Elemento? {
        guard el.id == id else { return el }
        guard Self.admisible(el), el.rutas.map(\.path) == autorizadas, procesos.fiable,
              procesos.appAbierta([bundleID]) == nil, procesos.usando(raiz.path) == nil,
              procesos.quienUsa(el) == nil, !cancelado() else { return nil }
        do {
            for u in el.rutas {
                _ = try BorradoVerificado(u, analizado: el.creadoParaAnalisis, cancelado: cancelado)
            }
            guard let fecha = el.cambioAnalizado else { return el }
            let limite = Int(fecha.timeIntervalSince1970)
            if Fechas.ultimoCambio(autorizadas, despuesDe: limite) <= limite { return el }
        } catch BorradoVerificado.Fallo.cambio {
            // La carpeta ya no es candidata a un borrado completo.
        } catch { return nil }

        var copia = el
        copia.rutas = []
        copia.tamanosRutas = []
        copia.tamano = 0
        let limite = ahora.timeIntervalSince1970 - Self.horas * 3600
        for g in grupos {
            guard Self.padres(g.carpeta, en: base, hasta: el.creadoParaAnalisis) == g.padres,
                  let nombres = Self.nombres(g.carpeta) else { continue }
            for (n, marca) in g.archivos {
                if cancelado() { return nil }
                guard nombres.contains(n), Self.simple(n, entre: nombres),
                      max(marca.cambio, marca.modificacion) <= limite,
                      marca.bloques <= el.bytesLiberables - copia.tamano else { continue }
                let u = g.carpeta.appendingPathComponent(n, isDirectory: false)
                guard Self.entrada(u, marca: marca),
                      let espacio = Privado.consultar(u.path), espacio.privado >= marca.bloques else { continue }
                copia.rutas.append(u)
                copia.tamanosRutas.append(marca.bloques)
                copia.tamano += marca.bloques
            }
        }
        guard !copia.rutas.isEmpty else { return nil }
        copia.liberable = copia.tamano
        copia.liberablesRutas = copia.tamanosRutas
        copia.retenido = 0
        copia.horasQuieto = Self.horas
        if case .app(let nombre, let claves) = el.enUso {
            copia.enUso = .app(nombre: nombre, claves: claves + [bundleID])
        }
        return copia
    }
}
