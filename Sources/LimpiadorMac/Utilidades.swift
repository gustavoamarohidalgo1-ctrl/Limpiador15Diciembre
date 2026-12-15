import AppKit
import Compression
import CoreServices
import CryptoKit
import Foundation
import Security

enum Shell {
    /// Ejecuta un programa y devuelve su salida estándar (stderr se descarta).
    /// Si tarda más de `limite` segundos, se detiene.
    /// `prioridad` baja (.utility) deja el disco y la CPU antes a lo que espera el usuario.
    /// `anotandoLecturas`: nace sin la política de no anotar lecturas de la app (`Escaner.lanzarAnotandoLecturas`), para
    /// lo que puede dejar procesos vivos.
    @discardableResult
    static func ejecutar(_ programa: String, _ argumentos: [String], limite: TimeInterval = 120,
                         prioridad: QualityOfService = .default, anotandoLecturas: Bool = false) -> (estado: Int32, salida: String) {
        final class Caja: @unchecked Sendable { var datos = Data() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: programa)
        p.arguments = argumentos
        p.qualityOfService = prioridad
        // Desde «/», no desde la carpeta en la que se abrió la app: el du que mide algo mientras se mira qué está abierto
        // marcaba como «en uso» el proyecto desde el que se lanzó el diagnóstico.
        p.currentDirectoryURL = URL(fileURLWithPath: "/")
        let tubo = Pipe()
        p.standardOutput = tubo
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let caja = Caja()
        let lectura = DispatchGroup()
        lectura.enter()
        DispatchQueue.global().async {
            caja.datos = tubo.fileHandleForReading.readDataToEndOfFile()
            lectura.leave()
        }
        do {
            if anotandoLecturas { try Escaner.lanzarAnotandoLecturas { try p.run() } } else { try p.run() }
        } catch {
            try? tubo.fileHandleForWriting.close()
            return (-1, "")
        }
        if lectura.wait(timeout: .now() + limite) == .timedOut {
            p.terminate()
            _ = lectura.wait(timeout: .now() + 1)
        }
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: caja.datos, as: UTF8.self))
    }

    /// Ejecuta un comando que cambia cosas (brew cleanup, git gc…) y devuelve su salida estándar y de errores juntas,
    /// para el historial. Va en su propio grupo de procesos: si pasa de `limite` segundos se detiene él y todo lo que haya
    /// lanzado (git gc lanza pack-objects, que si no seguiría escribiendo), primero con SIGTERM y a los 5 s con SIGKILL.
    /// `entorno` se añade al de la app. `agotado` dice si se detuvo por tiempo. Estado -1 si no se pudo lanzar.
    static func comando(_ programa: String, _ argumentos: [String], entorno: [String: String] = [:],
                        limite: TimeInterval) -> (estado: Int32, salida: String, agotado: Bool) {
        var tubo: [Int32] = [0, 0]
        guard pipe(&tubo) == 0 else { return (-1, "", false) }
        let (lectura, escritura) = (tubo[0], tubo[1])
        var acciones: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&acciones)
        defer { posix_spawn_file_actions_destroy(&acciones) }
        posix_spawn_file_actions_addopen(&acciones, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&acciones, escritura, 1)
        posix_spawn_file_actions_adddup2(&acciones, escritura, 2)
        var atributos: posix_spawnattr_t?
        posix_spawnattr_init(&atributos)
        defer { posix_spawnattr_destroy(&atributos) }
        // Su propio grupo de procesos (para poder detenerlo entero), sin heredar otros descriptores de la app y con las
        // señales como de costumbre.
        posix_spawnattr_setflags(&atributos, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF
                                                   | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&atributos, 0)
        var ninguna = sigset_t()
        sigemptyset(&ninguna)
        posix_spawnattr_setsigmask(&atributos, &ninguna)
        var todas = sigset_t()
        sigfillset(&todas)
        posix_spawnattr_setsigdefault(&atributos, &todas)

        var variables = ProcessInfo.processInfo.environment
        for (clave, valor) in entorno { variables[clave] = valor }
        let argv = ([programa] + argumentos).map { strdup($0) } + [nil]
        let envp = variables.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let lanzado = posix_spawn(&pid, programa, &acciones, &atributos, argv, envp)
        close(escritura)
        guard lanzado == 0 else {
            close(lectura)
            return (-1, "", false)
        }
        defer { close(lectura) }

        var salida = Data()
        var bufer = [UInt8](repeating: 0, count: 65_536)
        let inicio = Date()
        var finDeLectura = false
        var terminado = false
        var estado: Int32 = -1
        var agotado = false
        var matarEn: Date?
        var esperaFinal: Date?
        while true {
            if !finDeLectura {
                var p = pollfd(fd: lectura, events: Int16(POLLIN), revents: 0)
                if poll(&p, 1, 200) > 0 {
                    let n = read(lectura, &bufer, bufer.count)
                    if n > 0 {
                        // Del historial basta el final: como mucho 1 MB (conservar el final para ver el resumen de docker/brew).
                        salida.append(contentsOf: bufer[0..<n])
                        if salida.count > 1_000_000 {
                            salida.removeFirst(salida.count - 1_000_000)
                        }
                    } else if n == 0 || (errno != EINTR && errno != EAGAIN) {
                        finDeLectura = true
                    }
                }
            } else {
                usleep(50_000)
            }
            if !terminado {
                var st: Int32 = 0
                let w = waitpid(pid, &st, WNOHANG)
                if w == pid {
                    terminado = true
                    // Terminó con exit(n) (n) o por una señal (128 + señal), como lo cuenta la terminal.
                    estado = st & 0x7f == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f)
                    esperaFinal = Date().addingTimeInterval(2)
                } else if w < 0 && errno != EINTR {
                    terminado = true
                    esperaFinal = Date()
                }
            }
            // Lo que lanzó y siga escribiendo en la salida no lo retiene más de 2 s.
            if terminado && (finDeLectura || Date() > esperaFinal!) { break }
            if !agotado && Date().timeIntervalSince(inicio) > limite {
                agotado = true
                kill(-pid, SIGTERM)
                matarEn = Date().addingTimeInterval(5)
            }
            if let m = matarEn, Date() > m {
                kill(-pid, SIGKILL)
                matarEn = nil
            }
        }
        // Si se detuvo por tiempo y sigue vivo, que no quede nada suyo funcionando.
        if agotado && !terminado {
            kill(-pid, SIGKILL)
            usleep(200_000)
        }
        return (estado, String(decoding: salida, as: UTF8.self), agotado)
    }
}

enum Tamanos {
    /// Espacio real ocupado en disco (usa `du`, que es mucho más rápido que recorrer en Swift).
    static func de(_ url: URL) -> Int64 {
        let r = Shell.ejecutar("/usr/bin/du", ["-sk", url.path])
        let ultima = r.salida.split(separator: "\n").last ?? ""
        let kb = Int64(ultima.split(separator: "\t").first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
        return kb * 1024
    }

    /// Lo que ocupa una carpeta pequeña recorriéndola aquí mismo, contado como el índice (un archivo con varios
    /// enlaces, repartido entre ellos). Para las que el índice no registra por pequeñas (menos de 1 MB).
    static func recorriendo(_ ruta: String) -> Int64 {
        guard let rutaC = strdup(ruta) else { return 0 }
        defer { free(rutaC) }
        var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
        guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return 0 }
        defer { fts_close(fts) }
        var total: Int64 = 0
        while let e = fts_read(fts) {
            let tipo = Int32(e.pointee.fts_info)
            guard tipo != FTS_DP && tipo != FTS_DNR && tipo != FTS_ERR && tipo != FTS_NS else { continue }
            let st = e.pointee.fts_statp.pointee
            let enlaces = tipo == FTS_F ? max(1, Int64(st.st_nlink)) : 1
            total += Int64(st.st_blocks) * 512 / enlaces
        }
        return total
    }

    /// Tamaño de cada hijo directo de una carpeta (archivos y carpetas) sin depender de `du -a -d 1` (inválido en macOS 27).
    static func hijos(de url: URL) -> [(url: URL, tamano: Int64)] {
        let fm = FileManager.default
        guard let lista = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: []) else { return [] }
        var resultado: [(URL, Int64)] = []
        for item in lista {
            var st = stat()
            guard lstat(item.path, &st) == 0 else { continue }
            let modo = st.st_mode & S_IFMT
            if modo == S_IFDIR {
                resultado.append((item, recorriendo(item.path)))
            } else if modo == S_IFREG {
                resultado.append((item, Int64(st.st_blocks) * 512))
            }
        }
        return resultado.sorted { $0.1 > $1.1 }
    }
}

/// Lo que se libera de verdad al borrar un archivo. En APFS dos archivos pueden compartir los mismos bloques
/// (clones: lo que hacen «Duplicar» del Finder, `cp -c` o algunas compilaciones), y borrar uno no libera nada
/// mientras quede el otro.
enum Privado {
    struct Info {
        /// Bytes que usa solo este archivo: lo que se libera al borrarlo.
        let privado: Int64
        /// Identifica sus datos: los clones exactos de un archivo comparten el mismo.
        let clon: UInt64
        /// Cuántos archivos comparten esos datos (1 si no es un clon exacto; 0 si el sistema no lo dice).
        let copias: UInt32
    }

    /// No sigue enlaces. El índice deja sin atribuir los bytes de los archivos
    /// comprimidos o de aquellos volúmenes que no devuelven una medición fiable.
    static func consultar(_ ruta: UnsafePointer<CChar>) -> Info? {
        var lista = attrlist()
        lista.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        lista.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        lista.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_CLONE_REFCNT)
        // largo (4) + atributos devueltos (5 × 4) + tamaño privado (8) + id de los datos (8) + copias (4)
        var buf = (UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        let r = withUnsafeMutableBytes(of: &buf) { b in
            getattrlist(ruta, &lista, b.baseAddress, b.count, UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED))
        }
        guard r == 0 else { return nil }
        return withUnsafeBytes(of: &buf) { b -> Info? in
            // Los atributos vienen en orden y solo los que el sistema devolvió.
            let devueltos = b.load(fromByteOffset: 20, as: UInt32.self)
            guard devueltos & UInt32(ATTR_CMNEXT_PRIVATESIZE) != 0 else { return nil }
            let privado = b.loadUnaligned(fromByteOffset: 24, as: Int64.self)
            var o = 32
            var clon: UInt64 = 0
            if devueltos & UInt32(ATTR_CMNEXT_CLONEID) != 0 {
                clon = b.loadUnaligned(fromByteOffset: o, as: UInt64.self)
                o += 8
            }
            let copias = devueltos & UInt32(ATTR_CMNEXT_CLONE_REFCNT) != 0 ? b.loadUnaligned(fromByteOffset: o, as: UInt32.self) : 0
            return Info(privado: max(0, privado), clon: clon, copias: copias)
        }
    }

    static func consultar(_ ruta: String) -> Info? {
        ruta.withCString { consultar($0) }
    }

    /// Lo que se libera al borrar una carpeta entera: lo que sus archivos no comparten con otros (ATTR_CMNEXT_PRIVATESIZE),
    /// recorriendo como mucho `maximo` entradas, sin seguir enlaces ni salir del volumen. Los comprimidos por APFS no lo
    /// dicen y no se cuentan: mejor quedarse corto. 0 si no se puede recorrer.
    static func deCarpeta(_ ruta: String, maximo: Int = 200_000) -> Int64 {
        guard let rutaC = strdup(ruta) else { return 0 }
        defer { free(rutaC) }
        var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
        guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return 0 }
        defer { fts_close(fts) }
        var privado: Int64 = 0
        var vistos = 0
        while let e = fts_read(fts), vistos < maximo {
            vistos += 1
            switch Int32(e.pointee.fts_info) {
            case FTS_F:
                let st = e.pointee.fts_statp.pointee
                let bloques = Int64(st.st_blocks) * 512
                guard st.st_flags & UInt32(UF_COMPRESSED) == 0 else { continue }
                privado += consultar(e.pointee.fts_path).map { min($0.privado, bloques) } ?? bloques
            case FTS_D, FTS_SL, FTS_SLNONE:
                privado += Int64(e.pointee.fts_statp.pointee.st_blocks) * 512
            default:
                break
            }
        }
        return privado
    }
}

/// Instantáneas locales de Time Machine: mientras existan, lo que se borra sigue ocupando hasta que caducan.
enum Instantaneas {
    /// Cuántas hay en el disco de arranque (`tmutil listlocalsnapshots /`, solo lectura); nil si tmutil no contestó.
    static func locales() -> Int? {
        let r = Shell.ejecutar("/usr/bin/tmutil", ["listlocalsnapshots", "/"], limite: 15)
        return r.estado == 0 ? contar(r.salida) : nil
    }

    /// Una instantánea por línea («com.apple.TimeMachine.2026-10-08-120000.local»), tras la cabecera «Snapshots for disk /:».
    static func contar(_ salida: String) -> Int {
        salida.split(separator: "\n").filter { linea in
            !linea.hasPrefix("Snapshots for") && !linea.trimmingCharacters(in: .whitespaces).isEmpty
        }.count
    }

    /// Cuántas de esas son de Time Machine (las únicas que se ofrece adelgazar); nil si tmutil no contestó.
    static func deTimeMachine() -> Int? {
        let r = Shell.ejecutar("/usr/bin/tmutil", ["listlocalsnapshots", "/"], limite: 15)
        return r.estado == 0 ? contarDeTimeMachine(r.salida) : nil
    }

    static func contarDeTimeMachine(_ salida: String) -> Int {
        salida.split(separator: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("com.apple.TimeMachine.") }.count
    }

    /// Pide a macOS que adelgace las instantáneas locales de Time Machine del disco de arranque hasta liberar `bytes`, con
    /// la máxima urgencia (4): `tmutil thinlocalsnapshots / <bytes> 4`. Solo toca las de Time Machine (las de otras
    /// apps, no) y las copias del disco de copias de seguridad siguen intactas. Devuelve si terminó bien y su salida.
    static func adelgazar(bytes: Int64) -> (bien: Bool, salida: String) {
        let r = Shell.comando("/usr/bin/tmutil", ["thinlocalsnapshots", "/", String(max(1, bytes)), "4"], limite: 300)
        return (r.estado == 0 && !r.agotado, r.salida.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Lo que ocupa el volumen de datos fuera de lo que indexa la app: apps, /Library, Homebrew, /private, los recursos
/// que descarga macOS… Sirve para saber cuánto del disco quedó sin revisar (sobre todo lo que macOS no deja leer sin
/// Acceso total al disco). Se mide con du al terminar el análisis, no durante: a la vez lo hacía 2 s más lento.
enum MedidaFuera {
    /// Carpetas del volumen de datos que no están en tu carpeta personal: las de /usr/share/firmlinks y /private, y lo
    /// del volumen de datos que no se ve desde «/» (la información del sistema anterior y lo de la última actualización).
    static let rutas = ["/Applications", "/Library", "/opt", "/usr/local", "/private", "/System/Library/AssetsV2",
                        "/System/Library/Assets", "/System/Library/PreinstalledAssets", "/System/Library/PreinstalledAssetsV2",
                        "/System/Library/Caches", "/System/Library/Speech", "/cores",
                        "/System/Library/CoreServices/CoreTypes.bundle/Contents/Library", "/usr/libexec/cups", "/usr/share/snmp",
                        "/System/Volumes/Data/.PreviousSystemInformation", "/System/Volumes/Data/MobileSoftwareUpdate"]

    /// Las de los recursos que descarga macOS. Sus «.AssetData» son el contenido de una imagen (SecureAssetData) que
    /// macOS injerta encima, en el mismo volumen: du los contaba dos veces (2 GB en este Mac).
    static let deRecursos: Set<String> = ["/System/Library/AssetsV2", "/System/Library/Assets",
                                          "/System/Library/PreinstalledAssets", "/System/Library/PreinstalledAssetsV2"]

    /// Lo que ocupa cada carpeta (unos 10 s en este Mac, sobre todo /Applications). nil si alguna medida falló.
    static func medir() -> [String: Int64]? {
        final class Caja: @unchecked Sendable { var bytes: [String: Int64] = [:]; var fallos = 0 }
        let caja = Caja()
        let candado = NSLock()
        let lista = rutas.filter { Rutas.existe($0) }
        DispatchQueue.concurrentPerform(iterations: lista.count) { i in
            let ruta = lista[i]
            let bytes: Int64?
            if deRecursos.contains(ruta) {
                bytes = recursos(ruta)
            } else if ruta == "/Applications" {
                // Descontar clones APFS compartidos entre apps (p. ej. Word y PowerPoint) que `du` cuenta varias veces.
                bytes = du(ruta).map { max(0, $0 - clonesEnAplicaciones()) }
            } else if ruta == "/private" {
                // Los clones de firma de los navegadores (X/<id>.code_sign_clone) comparten casi todo con su app, que ya
                // cuenta /Applications: de ellos solo cuenta lo propio.
                bytes = du(ruta, ignorar: ["*.code_sign_clone"]).map { $0 + clonesDeFirmaPropios() }
            } else {
                bytes = du(ruta)
            }
            candado.lock()
            if let bytes { caja.bytes[ruta] = bytes } else { caja.fallos += 1 }
            candado.unlock()
        }
        return caja.fallos == 0 ? caja.bytes : nil
    }

    /// du de una carpeta sin pasar a otros volúmenes (-x) y sin lo que se llame como `ignorar` (-I). du acaba con error
    /// si hay carpetas sin permiso, pero el total de lo que pudo leer vale. Con prioridad baja, para no frenar lo que hace
    /// el usuario. nil si no contestó.
    static func du(_ ruta: String, ignorar: [String] = [], limite: TimeInterval = 180) -> Int64? {
        let r = Shell.ejecutar("/usr/bin/du", ["-skx"] + ignorar.flatMap { ["-I", $0] } + [ruta], limite: limite, prioridad: .utility)
        let ultima = r.salida.split(separator: "\n").last ?? ""
        return Int64(ultima.split(separator: "\t").first?.trimmingCharacters(in: .whitespaces) ?? "").map { $0 * 1024 }
    }

    /// Una carpeta de recursos de macOS sin contar dos veces lo injertado: du sin los «.AssetData» y, aparte, los que no
    /// tienen al lado la imagen de la que salen (esos serían datos de verdad).
    static func recursos(_ ruta: String) -> Int64? {
        guard let sin = du(ruta, ignorar: [".AssetData"]) else { return nil }
        return sin + assetDataSinImagen(en: ruta).reduce(Int64(0)) { $0 + (du($1) ?? 0) }
    }

    /// Los «.AssetData» de los recursos (<tipo>/<propósito>/<id>.asset/.AssetData) que no tienen al lado su imagen
    /// («SecureAssetData»). Solo se baja hasta los .asset: no se recorre lo de dentro.
    static func assetDataSinImagen(en ruta: String) -> [String] {
        guard let rutaC = strdup(ruta) else { return [] }
        defer { free(rutaC) }
        var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
        guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return [] }
        defer { fts_close(fts) }
        var r: [String] = []
        while let e = fts_read(fts) {
            guard Int32(e.pointee.fts_info) == FTS_D else { continue }
            let p = String(cString: e.pointee.fts_path)
            if p.hasSuffix(".asset") {
                var st = stat()
                if lstat(p + "/.AssetData", &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, lstat(p + "/SecureAssetData", &st) != 0 {
                    r.append(p + "/.AssetData")
                }
                fts_set(fts, e, FTS_SKIP)
            } else if e.pointee.fts_level >= 3 {
                fts_set(fts, e, FTS_SKIP)
            }
        }
        return r
    }

    /// Lo que ocupan de verdad tus clones de firma de /var/folders/…/X: lo que no comparten con su app.
    static func clonesDeFirmaPropios() -> Int64 {
        guard let x = Rutas.clonesDeFirma else { return 0 }
        return ((try? FileManager.default.contentsOfDirectory(atPath: x)) ?? []).reduce(Int64(0)) { suma, n in
            let ruta = x + "/" + n
            var st = stat()
            guard Rutas.esClonDeFirma(ruta), lstat(ruta, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return suma }
            return suma + Privado.deCarpeta(ruta)
        }
    }

    /// Exceso que `du /Applications` cuenta de más por clones APFS compartidos entre apps (p. ej. Word y PowerPoint):
    /// recorre `/Applications` sin seguir enlaces ni cruzar volúmenes, agrupa los archivos regulares (≥ 64 KiB) por su
    /// `clon` APFS (`ATTR_CMNEXT_CLONEID`, tanto comprimidos como sin comprimir) y suma `totalGrupo - maxArchivoGrupo`
    /// cuando hay ≥ 2 archivos con el mismo identificador de clon.
    static func clonesEnAplicaciones() -> Int64 {
        guard let rutaC = strdup("/Applications") else { return 0 }
        defer { free(rutaC) }
        var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
        guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return 0 }
        defer { fts_close(fts) }
        var grupos: [UInt64: (total: Int64, maximo: Int64, cuenta: Int)] = [:]
        var inodosConEnlaces = Set<UInt64>()
        while let e = fts_read(fts) {
            guard Int32(e.pointee.fts_info) == FTS_F else { continue }
            let st = e.pointee.fts_statp.pointee
            guard Int64(st.st_size) >= 65_536 else { continue }
            let ocupa = Int64(st.st_blocks) * 512
            guard ocupa > 0 else { continue }
            // `du` ya deduplica enlaces duros (mismo inodo): no descontarlos dos veces.
            if st.st_nlink > 1 && !inodosConEnlaces.insert(st.st_ino).inserted { continue }
            guard let info = Privado.consultar(e.pointee.fts_path), info.clon != 0 else { continue }
            if var g = grupos[info.clon] {
                g.total += ocupa
                if ocupa > g.maximo { g.maximo = ocupa }
                g.cuenta += 1
                grupos[info.clon] = g
            } else {
                grupos[info.clon] = (ocupa, ocupa, 1)
            }
        }
        var exceso: Int64 = 0
        for g in grupos.values where g.cuenta >= 2 {
            exceso += g.total - g.maximo
        }
        return exceso
    }
}

enum Fechas {
    static func modificacion(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Fecha de "último uso" según Spotlight, si la tiene.
    static func ultimoUsoSpotlight(_ url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }

    /// Último uso de un archivo: lo más reciente entre Spotlight y la fecha de modificación.
    static func ultimoUsoArchivo(_ url: URL) -> Date? {
        [ultimoUsoSpotlight(url), modificacion(url)].compactMap { $0 }.max()
    }

    /// Lo último que cambió (archivos y carpetas) dentro de esas rutas, en segundos desde 1970, recorriéndolas
    /// enteras (0 si no hay nada). Con `despuesDe`, para en cuanto encuentra algo más nuevo: basta para saber que
    /// algo cambió desde el análisis.
    static func ultimoCambio(_ rutas: [String], despuesDe limite: Int? = nil) -> Int {
        var mejor = 0
        for ruta in rutas {
            guard let rutaC = strdup(ruta) else { continue }
            defer { free(rutaC) }
            var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
            guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { continue }
            defer { fts_close(fts) }
            while let e = fts_read(fts) {
                let tipo = Int32(e.pointee.fts_info)
                guard tipo == FTS_F || tipo == FTS_D else { continue }
                mejor = max(mejor, Int(e.pointee.fts_statp.pointee.st_mtimespec.tv_sec))
                if let limite, mejor > limite { return mejor }
            }
        }
        return mejor
    }

    /// Lo último que cambió dentro de una carpeta que no está en el índice (mira hasta `maximo` archivos).
    static func masRecienteDentro(_ url: URL, maximo: Int = 20_000) -> Date? {
        var mejor = modificacion(url)
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.contentModificationDateKey]) else { return mejor }
        var vistos = 0
        for case let u as URL in e {
            vistos += 1
            if vistos > maximo { break }
            if let f = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, f > (mejor ?? .distantPast) {
                mejor = f
            }
        }
        return mejor
    }

    /// Cuándo llegó a este Mac (descarga, copia o instalación), según Spotlight.
    static func agregadoSpotlight(_ url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemDateAdded) as? Date
    }
}

enum Rutas {
    /// Solo en modo diagnóstico, LIMPIADOR_CASA analiza una carpeta de prueba en lugar de la tuya.
    static let home: URL = {
        if CommandLine.arguments.contains("--diagnostico"), let prueba = ProcessInfo.processInfo.environment["LIMPIADOR_CASA"] {
            return URL(fileURLWithPath: prueba, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }()
    /// Se analiza una carpeta de prueba (LIMPIADOR_CASA): lo que se mide del disco de verdad no casa con ella.
    static let casaDePrueba = home.standardizedFileURL.path != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
    static func enHome(_ rel: String) -> URL { home.appendingPathComponent(rel) }
    static func existe(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    static func existe(_ ruta: String) -> Bool { FileManager.default.fileExists(atPath: ruta) }

    static func esCarpeta(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }

    static func hijos(_ url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey])) ?? []
    }

    static func padre(_ ruta: String) -> String { (ruta as NSString).deletingLastPathComponent }
    static func nombre(_ ruta: String) -> String { (ruta as NSString).lastPathComponent }

    /// La ruta sin enlaces. A diferencia de `resolvingSymlinksInPath`, conserva el «/private» de /private/var y /private/tmp.
    /// Nunca colapsa léxicamente «symlink/..» antes de consultar al kernel (`realpath`).
    static func real(_ url: URL) -> String {
        let cruda = url.path
        if let r = realpath(cruda, nil) {
            defer { free(r) }
            return String(cString: r)
        }
        // Si quedan segmentos «..» que el kernel no pudo resolver (ruta inexistente o enlace roto), devolverla sin
        // colapsar léxicamente para que `Seguridad` pueda rechazarla en lugar de ocultar un salto por symlink.
        if cruda.contains("/../") || cruda.hasSuffix("/..") || cruda.split(separator: "/").contains("..") {
            return cruda
        }
        // Si la ruta no existe aún o es un enlace roto, resolver el padre real si no hay segmentos «..» ambiguos.
        let padre = url.deletingLastPathComponent()
        let nombre = url.lastPathComponent
        if nombre != "." && nombre != "..",
           let rp = realpath(padre.path, nil) {
            defer { free(rp) }
            let base = String(cString: rp)
            return base == "/" ? "/" + nombre : base + "/" + nombre
        }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Solo en modo diagnóstico con una casa de prueba: una variable de entorno que sustituye una carpeta del sistema
    /// por otra de prueba (con su ruta real), para probar sin tocar las de verdad.
    private static func dePrueba(_ variable: String) -> String? {
        guard casaDePrueba, let valor = ProcessInfo.processInfo.environment[variable], let real = realpath(valor, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    /// La carpeta de temporales que comparten todos los programas (/tmp). En las pruebas, LIMPIADOR_TMP.
    static let tmp: String = dePrueba("LIMPIADOR_TMP") ?? "/private/tmp"

    /// Dónde puede estar Homebrew: /opt/homebrew (Apple Silicon) y /usr/local (Intel). En una casa de prueba, solo el
    /// Homebrew de prueba de LIMPIADOR_HOMEBREW (o ninguno): nunca el de verdad.
    static let homebrew: [String] = casaDePrueba ? dePrueba("LIMPIADOR_HOMEBREW").map { [$0] } ?? []
                                                 : ["/opt/homebrew", "/usr/local"]

    /// Lo tuyo en /tmp (lo que dejan programas y scripts), sin lo que usan la terminal y el sistema.
    static func tuyoEnTmp() -> [String] {
        let otros = ["tmux-", "com.apple.", "claude-", "commandcode-", "launchd", "ssh-", "screen", "powerlog", ".", "vscode-"]
        return ((try? FileManager.default.contentsOfDirectory(atPath: tmp)) ?? []).sorted().compactMap { n in
            guard !otros.contains(where: { n.hasPrefix($0) }) else { return nil }
            let p = tmp + "/" + n
            var st = stat()
            guard lstat(p, &st) == 0, st.st_uid == getuid() else { return nil }
            let tipo = st.st_mode & S_IFMT
            return tipo == S_IFDIR || tipo == S_IFREG ? p : nil
        }
    }

    /// Las carpetas de trabajo de las sesiones de agentes en /tmp (`claude-<tu uid>/<proyecto>/<sesión>` y
    /// `commandcode-<tu uid>/<proyecto>/<sesión>`) y lo que dejaron suelto en esas raíces: son tuyas, pero no se ofrecen
    /// con lo demás de /tmp, porque pueden tener resultados de un trabajo que quieras leer (ver `Escaner.sesionesDeAgentes`).
    /// Solo carpetas.
    static func sesionesDeAgentes() -> [String] {
        let uid = getuid()
        func carpetasTuyas(_ ruta: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: ruta)) ?? []).sorted().compactMap { n in
                let p = ruta + "/" + n
                var st = stat()
                guard lstat(p, &st) == 0, st.st_uid == uid, st.st_mode & S_IFMT == S_IFDIR else { return nil }
                return p
            }
        }
        var r: [String] = []
        for raiz in [tmp + "/claude-\(uid)", tmp + "/commandcode-\(uid)"] {
            for p in carpetasTuyas(raiz) {
                let n = nombre(p)
                if n.hasPrefix("-") {
                    // «-Users-gustavo-Proyecto»: la carpeta de un proyecto, con una carpeta por sesión dentro.
                    r += carpetasTuyas(p)
                } else if n == "scratchpad" {
                    let hijas = carpetasTuyas(p)
                    r += hijas.isEmpty ? [p] : hijas
                } else {
                    r.append(p)
                }
            }
        }
        // Nunca la que contiene la carpeta que se analiza (una casa de prueba): es la sesión que la está usando.
        let casa = real(home)
        return r.filter { p in casa != p && !casa.hasPrefix(p + "/") && !p.hasPrefix(casa + "/") }
    }

    /// Temporales (T) y cachés (C) que macOS guarda para este usuario en /var/folders, con su ruta real («/private/var/…»).
    /// En las pruebas, LIMPIADOR_TEMPORALES es una carpeta con T y C dentro.
    static let temporalesDelSistema: [String] = {
        if let prueba = dePrueba("LIMPIADOR_TEMPORALES") { return [prueba + "/T", prueba + "/C"] }
        return [_CS_DARWIN_USER_TEMP_DIR, _CS_DARWIN_USER_CACHE_DIR].compactMap { clave in
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard confstr(clave, &buf, buf.count) > 0, let real = realpath(buf, nil) else { return nil }
            defer { free(real) }
            let ruta = String(cString: real)
            return ruta.hasPrefix("/private/var/folders/") ? ruta : nil
        }
    }()

    /// Devuelve la ruta real del clon transitorio de firma (`X/<bundleID>.code_sign_clone`) de una app,
    /// si existe y pertenece al usuario actual (búsqueda insensible a mayúsculas en `Rutas.clonesDeFirma`).
    static func clonDeFirma(paraBundleID id: String) -> String? {
        guard let x = Self.clonesDeFirma, !id.isEmpty else { return nil }
        let objetivo = id.lowercased() + ".code_sign_clone"
        let entradas = (try? FileManager.default.contentsOfDirectory(atPath: x)) ?? []
        guard let entrada = entradas.first(where: { $0.lowercased() == objetivo }) else { return nil }
        let ruta = x + "/" + entrada
        var st = stat()
        guard Self.esClonDeFirma(ruta),
              lstat(ruta, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid() else { return nil }
        return ruta
    }
}

/// Reglas que impiden borrar cosas importantes pase lo que pase.
enum Seguridad {
    private static let protegidas: Set<String> = {
        let h = Rutas.real(Rutas.home).lowercased()
        let rel = ["", "Library", "Library/Caches", "Library/Application Support", "Library/Preferences",
                   "Library/Logs", "Library/Containers", "Library/Group Containers", "Library/Keychains",
                   "Library/Mail", "Library/Messages", "Library/Mobile Documents", "Library/CloudStorage",
                   "Library/LaunchAgents", "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures",
                   "Public", "Applications", ".Trash", ".ssh", ".gnupg", ".config", ".local", ".cache", ".npm",
                   ".gradle", ".android", ".android/avd"]
        return Set(rel.map { ($0.isEmpty ? h : h + "/" + $0).lowercased() })
    }()

    static func sePuedeBorrar(_ url: URL) -> Bool {
        var st = stat()
        let esEnlace = lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
        // Para un enlace simbólico (también roto), se valida su propia ubicación (no el destino al que apunta).
        let p: String
        if esEnlace {
            let base = Rutas.real(url.deletingLastPathComponent())
            p = base == "/" ? "/" + url.lastPathComponent : base + "/" + url.lastPathComponent
        } else {
            p = Rutas.real(url)
        }
        // Rechazar cualquier ruta no resuelta que aún conserve segmentos «..».
        guard !p.contains("/../"), !p.hasSuffix("/.."), !p.split(separator: "/").contains("..") else { return false }
        let h = Rutas.real(Rutas.home)
        let pl = p.lowercased()
        let enTemporales = Rutas.temporalesDelSistema.contains { p.hasPrefix($0 + "/") } || (p.hasPrefix("/private/tmp/") && esTuyo(p))
            // De la carpeta X de /var/folders, solo los clones de firma de los navegadores («<id>.code_sign_clone»).
            || (Rutas.esClonDeFirma(p) && Rutas.nombre(p).lowercased() != "com.brave.browser.code_sign_clone" && esTuyo(p))
            || Rutas.esGeneracionBrave(p)
        guard p.hasPrefix(h + "/") || (p.hasPrefix("/Users/Shared/") && esTuyo(p)) || enTemporales || esAppBorrable(p) || esDelSistemaBorrable(p) else { return false }
        if protegidas.contains(pl) { return false }
        if pl.contains("/library/keychains")
            || pl.contains("/.ssh/") || pl.hasSuffix("/.ssh")
            || pl.contains("/.gnupg/") || pl.hasSuffix("/.gnupg")
            || pl.contains("/.git/") || pl.hasSuffix("/.git") { return false }
        // Protección recursiva de datos críticos de usuario dentro de ~/ (correo salvo RemoteContentURLCache,
        // mensajes, iCloud Drive, otras nubes, fototecas y cuentas).
        let hl = h.lowercased()
        if pl.hasPrefix(hl + "/") {
            let dentro = String(pl.dropFirst(hl.count)) + "/"
            if dentro.hasPrefix("/library/mail/") && !dentro.contains("/maildata/remotecontenturlcache/") { return false }
            let carpetasProhibidas = ["/library/messages/", "/library/mobile documents/", "/library/cloudstorage/",
                                      "/library/photos/", "/library/accounts/"]
            if carpetasProhibidas.contains(where: { dentro.hasPrefix($0) }) || dentro.contains(".photoslibrary/") { return false }
        }
        // Nunca se borra una llave de firma o secreto suelto, aunque alguien lo seleccione.
        return !nombreProtegido(Rutas.nombre(p))
    }

    private static let extensionesPrivadas: Set<String> = ["jks", "keystore", "p12", "pfx", "p8", "kdbx"]
    private static let nombresPrivados: Set<String> = [
        "id_rsa", "id_ed25519", "id_ecdsa", ".netrc", ".env", ".git", ".gnupg", ".ssh",
        "localhistory", "pg_version", "pg_wal"
    ]

    /// La misma política para una selección directa y para cada componente de un árbol.
    /// El recorrido por descriptores no necesita resolver la ruta de cada paquete de Bun.
    static func nombreProtegido(_ nombre: String) -> Bool {
        let n = nombre.lowercased()
        if nombresPrivados.contains(n) || n.hasPrefix(".env.") || n.hasSuffix(".photoslibrary") { return true }
        guard let punto = n.lastIndex(of: ".") else { return false }
        return extensionesPrivadas.contains(String(n[n.index(after: punto)...]))
    }

    /// Lo que se puede cambiar sin borrarlo (comprimirlo): solo lo que está dentro de tu carpeta personal, y nunca tus
    /// llaveros, correo, mensajes, fotos, lo que sincronizan iCloud u otras nubes, los datos de las apps aisladas
    /// (Containers) ni las carpetas de llaves (.ssh, .gnupg). También el Cellar/Caskroom/Library/Homebrew de Homebrew
    /// propio (`uid`) y, con `apps` (comprimir una app instalada, E11), lo que está dentro de una app propia (`appPropia`).
    static func sePuedeModificar(_ url: URL, apps: Bool = false) -> Bool {
        let p = Rutas.real(url)
        guard !p.contains("/../"), !p.hasSuffix("/.."), !p.split(separator: "/").contains("..") else { return false }
        let h = Rutas.real(Rutas.home)
        if apps, let app = appPropia(p) { return p == app || p.hasPrefix(app + "/") }
        if esHomebrewPropio(p) { return true }
        guard p.hasPrefix(h + "/") else { return false }
        // Si Escritorio o Documentos están sincronizados en iCloud, no se comprimen/clonan para evitar re-subidas.
        if (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true { return false }
        let dentro = (String(p.dropFirst(h.count)) + "/").lowercased()
        // Excepción estrecha y de solo compresión sin pérdida para los paquetes descargables de complementos de Office.
        if dentro.hasPrefix("/library/group containers/ubf8t346g9.office/solutionpackages/") { return true }
        let prohibidas = ["/library/keychains/", "/library/mail/", "/library/messages/", "/library/mobile documents/",
                          "/library/cloudstorage/", "/library/photos/", "/library/containers/", "/library/group containers/",
                          "/pictures/", "/.trash/", "/.ssh/", "/.gnupg/"]
        return !prohibidas.contains { dentro.hasPrefix($0) } && !dentro.contains(".photoslibrary/") && !dentro.contains("/.ssh/") && !dentro.contains("/.gnupg/")
    }

    /// Cellar, Caskroom o Library/Homebrew de un Homebrew propiedad del usuario actual (compresión transparente APFS segura, sin tocar etc/var/taps).
    static func esHomebrewPropio(_ p: String) -> Bool {
        let uid = getuid()
        for prefijo in Rutas.homebrew {
            let base = Rutas.real(URL(fileURLWithPath: prefijo))
            for sub in ["/Cellar", "/Caskroom", "/Library/Homebrew"] {
                let raiz = base + sub
                guard p == raiz || p.hasPrefix(raiz + "/") else { continue }
                var st = stat()
                if lstat(raiz, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == uid { return true }
            }
        }
        return false
    }

    /// Las carpetas de apps instaladas que se pueden comprimir: /Applications y ~/Applications (y una carpeta dentro,
    /// como /Applications/Utilidades). En las pruebas (casa de prueba), solo la ~/Applications de la casa.
    static var carpetasDeApps: [String] {
        let propias = Rutas.real(Rutas.enHome("Applications"))
        return Rutas.casaDePrueba ? [propias] : ["/Applications", propias]
    }

    /// La app propia (su .app, con la ruta real) que contiene la ruta `p` (ya real), si la hay: una app de
    /// `carpetasDeApps` (o de una carpeta dentro) que es tuya (su dueño eres tú), tiene identificador y no es de Apple, no
    /// viene de la App Store (sin Contents/_MASReceipt: la tienda comprueba sus archivos) y no es LimpiadorMac. Las de
    /// otro dueño (root: Office, zoom) necesitan la contraseña de administrador y no se tocan.
    static func appPropia(_ p: String) -> String? {
        for carpeta in carpetasDeApps where p.hasPrefix(carpeta + "/") {
            let partes = p.dropFirst(carpeta.count + 1).split(separator: "/", omittingEmptySubsequences: false)
            // La primera .app de la ruta, en el primer o el segundo nivel.
            guard let i = partes.prefix(2).firstIndex(where: { $0.hasSuffix(".app") }) else { continue }
            let app = carpeta + "/" + partes[...i].joined(separator: "/")
            var st = stat()
            guard lstat(app, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid(),
                  let id = Bundle(path: app)?.bundleIdentifier?.lowercased(), !id.hasPrefix("com.apple."),
                  id != "com.gustavo.limpiadormac", !Rutas.existe(app + "/Contents/_MASReceipt") else { return nil }
            return app
        }
        return nil
    }

    /// En /tmp hay cosas de otros usuarios y del sistema: solo se toca lo que es tuyo.
    private static func esTuyo(_ p: String) -> Bool {
        var st = stat()
        return lstat(p, &st) == 0 && st.st_uid == getuid()
    }

    /// Una app de Aplicaciones (o de una carpeta dentro) que no es de Apple, o un instalador de macOS.
    private static func esAppBorrable(_ p: String) -> Bool {
        guard p.hasSuffix(".app") else { return false }
        let padre = Rutas.padre(p)
        guard padre == "/Applications" || Rutas.padre(padre) == "/Applications" else { return false }
        guard let id = Bundle(path: p)?.bundleIdentifier?.lowercased(), id != "com.gustavo.limpiadormac" else { return false }
        return !id.hasPrefix("com.apple.") || id.hasPrefix("com.apple.installassistant")
    }

    /// Comprueba si la app tiene Acceso total al disco (prueba varias carpetas protegidas por TCC por si el usuario nunca abrió Safari).
    static func tieneAccesoTotal() -> Bool {
        let pruebas = ["Library/Safari", "Library/Mail", "Library/Messages", "Library/Cookies"]
        var existioAlguna = false
        for rel in pruebas {
            let p = Rutas.enHome(rel).path
            var st = stat()
            guard lstat(p, &st) == 0 else { continue }
            existioAlguna = true
            if (try? FileManager.default.contentsOfDirectory(atPath: p)) != nil { return true }
        }
        return !existioAlguna && (try? FileManager.default.contentsOfDirectory(atPath: "/Library/Application Support/com.apple.TCC")) != nil
    }
}

/// Lo que está instalado en este Mac, para saber qué carpetas son restos y a quién pertenece cada cosa.
struct AppsInstaladas {
    private(set) var bundleIDs: Set<String> = []
    private(set) var fabricantes: Set<String> = []   // "com.google", "us.zoom"…
    private(set) var nombres: Set<String> = []        // coincidencia flexible
    private(set) var nombresExactos: Set<String> = [] // procesos del sistema, comandos
    private(set) var comandos: Set<String> = []
    /// Apps en /Applications (para saber si una copia suelta sobra).
    private(set) var idsEnAplicaciones: Set<String> = []
    /// Dónde está cada una de esas apps, por su identificador en minúsculas: para comparar su versión con la de la copia.
    private(set) var rutasEnAplicaciones: [String: [String]] = [:]
    /// Códigos de desarrollador (Team ID) y carpetas compartidas («group.…») de las apps instaladas,
    /// leídos de su firma: así «UBF8T346G9.Office» se reconoce como de Microsoft Office.
    private let firmas = Firmas()

    /// Leer todas las firmas tarda segundos: solo se leen si aparece una carpeta que las necesita, y en paralelo.
    final class Firmas: @unchecked Sendable {
        fileprivate var apps: [URL] = []
        private var leidas: (equipos: Set<String>, grupos: Set<String>)?
        private let candado = NSLock()

        var datos: (equipos: Set<String>, grupos: Set<String>) {
            candado.lock()
            defer { candado.unlock() }
            if let leidas { return leidas }
            var equipos = Set<String>()
            var grupos = Set<String>()
            let lista = apps
            let juntar = NSLock()
            DispatchQueue.concurrentPerform(iterations: lista.count) { i in
                let (equipo, suyos) = Self.leer(lista[i])
                juntar.lock()
                if let equipo { equipos.insert(equipo) }
                grupos.formUnion(suyos)
                juntar.unlock()
            }
            leidas = (equipos, grupos)
            return (equipos, grupos)
        }

        private static func leer(_ url: URL) -> (String?, [String]) {
            var codigo: SecStaticCode?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &codigo) == errSecSuccess, let codigo else { return (nil, []) }
            var info: CFDictionary?
            guard SecCodeCopySigningInformation(codigo, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let d = info as? [String: Any] else { return (nil, []) }
            let equipo = (d[kSecCodeInfoTeamIdentifier as String] as? String).flatMap { $0.isEmpty ? nil : $0.uppercased() }
            let grupos = ((d[kSecCodeInfoEntitlementsDict as String] as? [String: Any])?["com.apple.security.application-groups"] as? [String]) ?? []
            return (equipo, grupos.map { $0.lowercased() })
        }
    }
    private var nombrePorID: [String: String] = [:]
    private var nombrePorNombre: [String: String] = [:]
    /// Identificadores de las apps de Aplicaciones (/Applications, /System/Applications y ~/Applications) por su nombre
    /// normalizado (el de la carpeta, CFBundleName y CFBundleDisplayName). No están las que van dentro de los datos de otra
    /// (Claude Code, que Claude guarda en su carpeta de Application Support).
    private var idsDeAplicaciones: [String: Set<String>] = [:]
    /// Programas de tu carpeta personal que abre algún comando de la terminal: ruta real → comando.
    private var puntosDeEntrada: [String: String] = [:]
    /// Carpetas del PATH de tu terminal que están dentro de tu carpeta personal (~/.local/bin, ~/.grok/bin…).
    private(set) var pathEnCasa: [String] = []
    /// El PATH de tu terminal entero y en orden: al escribir un comando, la terminal usa el primero que encuentra.
    private(set) var pathTerminal: [String] = []

    static func normalizar(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func cargar(appsExtra: [String] = []) -> AppsInstaladas {
        var r = AppsInstaladas()
        let fm = FileManager.default
        var carpetas = ["/Applications", "/System/Applications", Rutas.enHome("Applications").path,
                        "/System/Library/CoreServices", "/Applications/Xcode.app/Contents/Applications",
                        "/Applications/Xcode.app/Contents/Developer/Applications", "/Library/Application Support"]
        // Al ejecutarse como root (`Rutas.home` apunta a `/var/root`), incluir también `~/Applications` del usuario
        // activo en consola para no marcar servicios de sus apps como huérfanos.
        var appsUsuarioConsola: String? = nil
        if geteuid() == 0, let appsUsuario = appsDelUsuarioDeConsola(), !carpetas.contains(appsUsuario) {
            carpetas.append(appsUsuario)
            appsUsuarioConsola = appsUsuario
        }
        for carpeta in carpetas {
            guard let e = fm.enumerator(at: URL(fileURLWithPath: carpeta), includingPropertiesForKeys: nil,
                                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in e {
                if e.level > 3 { e.skipDescendants(); continue }
                guard url.pathExtension == "app" else { continue }
                r.agregarApp(url, enAplicaciones: carpeta == "/Applications", appsUsuario: appsUsuarioConsola)
            }
        }
        // Apps que viven fuera de Aplicaciones (en el Escritorio, en Descargas…) también cuentan.
        for ruta in appsExtra { r.agregarApp(URL(fileURLWithPath: ruta), enAplicaciones: false) }

        for app in NSWorkspace.shared.runningApplications {
            if let id = app.bundleIdentifier { r.agregarBundleID(id, nombre: app.localizedName) }
            if let n = app.localizedName { r.agregarNombre(n) }
        }
        // Procesos y componentes del sistema: sus carpetas nunca son «restos».
        for dir in ["/usr/libexec", "/usr/sbin", "/usr/bin", "/System/Library/PrivateFrameworks",
                    "/System/Library/Frameworks", "/System/Library/CoreServices"] {
            for n in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
                r.nombresExactos.insert(normalizar((n as NSString).deletingPathExtension))
            }
        }
        // Homebrew: fórmulas (comandos) y casks (apps).
        for dir in ["/opt/homebrew/Cellar", "/usr/local/Cellar"] {
            for n in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] { r.agregarComando(n) }
        }
        for dir in ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"] {
            // Un cask cuya app se borró a mano no cuenta: así se ven sus restos (`Escaner.caskSinApp`).
            for n in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !Escaner.caskSinApp(dir + "/" + n) {
                r.agregarNombre(n); r.agregarComando(n)
            }
        }
        // Comandos instalados: el PATH real de la terminal más los sitios habituales.
        var rutasComandos = Set(["/opt/homebrew/bin", "/usr/local/bin", Rutas.enHome(".local/bin").path,
                                 Rutas.enHome(".npm-global/bin").path, Rutas.enHome(".bun/bin").path,
                                 Rutas.enHome(".cargo/bin").path, "/opt/homebrew/lib/node_modules",
                                 "/usr/local/lib/node_modules", Rutas.enHome(".local/share/uv/tools").path,
                                 Rutas.enHome(".local/pipx/venvs").path])
        let path = pathDeLaTerminal()
        r.pathTerminal = path
        rutasComandos.formUnion(path)
        for version in (try? fm.contentsOfDirectory(atPath: Rutas.enHome(".nvm/versions/node").path)) ?? [] {
            rutasComandos.insert(Rutas.enHome(".nvm/versions/node/\(version)/bin").path)
        }
        let home = Rutas.home.path + "/"
        r.pathEnCasa = path.filter { Rutas.real(URL(fileURLWithPath: $0)).hasPrefix(home) }
        for dir in rutasComandos {
            let enCasa = Rutas.real(URL(fileURLWithPath: dir)).hasPrefix(home)
            for n in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
                r.agregarComando(n)
                // A dónde lleva cada comando, si es a algo de tu carpeta (~/.codex/packages/…, ~/.opencode/bin/…).
                let ruta = dir + "/" + n
                var st = stat()
                guard enCasa || (lstat(ruta, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK) else { continue }
                let real = Rutas.real(URL(fileURLWithPath: ruta))
                if real.hasPrefix(home) { r.puntosDeEntrada[real] = n }
            }
        }
        return r
    }

    /// El comando de la terminal (codex, opencode…) cuyo programa vive dentro de esa carpeta, si hay alguno.
    func comandoDentro(de carpeta: String) -> String? {
        let base = Rutas.real(URL(fileURLWithPath: carpeta)) + "/"
        return puntosDeEntrada.first { $0.key.hasPrefix(base) }?.value
    }

    /// Devuelve `<home del usuario de consola>/Applications` inspeccionando `/dev/console` (`stat` + `getpwuid_r`).
    private static func appsDelUsuarioDeConsola() -> String? {
        var st = stat()
        guard stat("/dev/console", &st) == 0, st.st_uid != 0 else { return nil }
        var pw = passwd()
        var ptr: UnsafeMutablePointer<passwd>?
        var buf = [CChar](repeating: 0, count: 4096)
        let dir: String? = buf.withUnsafeMutableBufferPointer { b in
            guard let base = b.baseAddress,
                  getpwuid_r(st.st_uid, &pw, base, b.count, &ptr) == 0,
                  let valido = ptr, let dirC = valido.pointee.pw_dir else { return nil }
            return String(cString: dirC)
        }
        guard let dir, !dir.isEmpty, dir != "/" else { return nil }
        return dir.hasSuffix("/") ? dir + "Applications" : dir + "/Applications"
    }

    /// El PATH que ve tu terminal (incluye lo que agregan .zshrc y los instaladores).
    private static func pathDeLaTerminal() -> [String] {
        // Nunca ejecutar un shell interactivo de usuario (/bin/zsh -lic) con privilegios de root (riesgo LPE y permisos).
        if geteuid() == 0 {
            return ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"]
        }
        // En las pruebas (casa de prueba), el PATH de prueba.
        if Rutas.casaDePrueba, let path = ProcessInfo.processInfo.environment["LIMPIADOR_PATH"] {
            return path.split(separator: ":").map(String.init)
        }
        // Abierta desde la terminal (modo diagnóstico) ya tenemos su PATH. Y un zsh interactivo con terminal puede
        // quedarse esperando una respuesta de algo del .zshrc hasta agotar el tiempo.
        if isatty(STDIN_FILENO) != 0 || isatty(STDOUT_FILENO) != 0, let path = ProcessInfo.processInfo.environment["PATH"] {
            return path.split(separator: ":").map(String.init)
        }
        // Sin la política de no anotar lecturas: lo que el .zshrc deje funcionando (un daemon, tmux…) la heredaría para
        // siempre, y lo que se use dentro ya no anotaría ninguna.
        let salida = Shell.ejecutar("/bin/zsh", ["-lic", "print -r -- __PATH__$PATH"], limite: 4, anotandoLecturas: true).salida
        guard let linea = salida.split(separator: "\n").last(where: { $0.hasPrefix("__PATH__") }) else { return [] }
        return linea.dropFirst(8).split(separator: ":").map(String.init)
    }

    private mutating func agregarApp(_ url: URL, enAplicaciones: Bool, appsUsuario: String? = nil) {
        let visible = url.deletingPathExtension().lastPathComponent
        agregarNombre(visible)
        guard let b = Bundle(url: url) else { return }
        if let id = b.bundleIdentifier {
            agregarBundleID(id, nombre: visible)
            var deAplicaciones = ["/Applications/", "/System/Applications/", Rutas.enHome("Applications").path + "/"]
            if let appsUsuario { deAplicaciones.append(appsUsuario + "/") }
            if deAplicaciones.contains(where: { url.path.hasPrefix($0) }) {
                for n in [visible] + ["CFBundleName", "CFBundleDisplayName"].compactMap({ b.infoDictionary?[$0] as? String }) {
                    let k = Self.normalizar(n)
                    if !k.isEmpty { idsDeAplicaciones[k, default: []].insert(id.lowercased()) }
                }
            }
            if enAplicaciones {
                idsEnAplicaciones.insert(id.lowercased())
                rutasEnAplicaciones[id.lowercased(), default: []].append(url.path)
            }
        }
        if !url.path.hasPrefix("/System/") { firmas.apps.append(url) }
        for clave in ["CFBundleName", "CFBundleDisplayName", "CFBundleExecutable"] {
            if let v = b.infoDictionary?[clave] as? String {
                let k = Self.normalizar(v)
                nombres.insert(k)
                if nombrePorNombre[k] == nil { nombrePorNombre[k] = visible }
            }
        }
    }

    /// «UBF8T346G9.Office» → «UBF8T346G9»: el código de 10 caracteres del desarrollador, si lo tiene.
    static func equipo(de carpeta: String) -> String? {
        guard let punto = carpeta.firstIndex(of: ".") else { return nil }
        let prefijo = carpeta[..<punto]
        guard prefijo.count == 10, prefijo.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }),
              prefijo.contains(where: \.isNumber) else { return nil }
        return String(prefijo)
    }

    private mutating func agregarNombre(_ n: String) {
        let k = Self.normalizar(n)
        guard !k.isEmpty else { return }
        nombres.insert(k)
        if nombrePorNombre[k] == nil { nombrePorNombre[k] = n }
    }

    private mutating func agregarComando(_ n: String) {
        let k = Self.normalizar(n)
        guard !k.isEmpty else { return }
        comandos.insert(k)
        nombresExactos.insert(k)
    }

    private mutating func agregarBundleID(_ id: String, nombre: String?) {
        let l = id.lowercased()
        bundleIDs.insert(l)
        if let nombre, nombrePorID[l] == nil { nombrePorID[l] = nombre }
        // El «fabricante» (com.google.xxx -> google) también cuenta: muchas apps
        // guardan sus datos en una carpeta con el nombre de la empresa.
        let partes = l.split(separator: ".")
        if partes.count >= 2 {
            nombres.insert(Self.normalizar(String(partes[1])))
            fabricantes.insert(partes.prefix(2).joined(separator: "."))
        }
        if let ultima = partes.last { nombres.insert(Self.normalizar(String(ultima))) }
    }

    /// Carpetas de macOS o genéricas que nunca se consideran restos.
    private static let ignorar: Set<String> = [
        "addressbook", "animoji", "callhistorydb", "callhistorytransactions", "categories", "clouddocs",
        "crashreporter", "differentialprivacy", "diskimages", "facetime", "fileprovider", "intelligenceflow",
        "knowledge", "music", "sesstorage", "appsubscriptions", "defaultstore", "defaultstoreshm",
        "defaultstorewal", "mobilesync", "icloud", "dock", "syncservices", "cef", "electron", "caches",
        "askpermission", "homekit", "mail", "safari", "photos", "contacts", "calendars", "notes", "reminders",
        "stocks", "weather", "maps", "news", "tv", "podcasts", "books", "shortcuts", "siri", "voicememos",
        "com", "org", "net", "io", "app", "apps", "data", "storage", "backups", "temp", "tmp", "logs",
        "instruments", "xcode", "simulator", "coresimulator", "developer", "java", "python", "node",
        "accounts", "identityservices", "diagnosticreports", "avatarcacheindex", "mobilemeaccounts",
        "tokenbucketratelimiter", "contextstoreagent", "loginwindow", "pbs", "mbuseragent",
        "networkserviceproxy", "familycircle", "coreparsec", "keychains", "limpiadormac", "geoservices",
        "cloudkit", "passkit", "familycircled", "sharedfilelistd", "localizationswitcherd",
    ]

    /// Decide si una carpeta pertenece a algo que sigue instalado.
    func estaInstalado(carpeta: String) -> Bool {
        var l = carpeta.lowercased()
        if l.hasPrefix("com.apple.") || l.contains("group.com.apple.") || l.hasPrefix("apple") { return true }
        // Carpetas compartidas: «group.com.empresa.app» o «EQUIPO.algo». La firma de las apps dice de quién son.
        let equipo = Self.equipo(de: carpeta)
        if equipo != nil || l.hasPrefix("group.") {
            let f = firmas.datos
            // Si no se pudo leer ninguna firma, mejor no decidir: estas carpetas guardan licencias, sesiones y chats.
            if f.equipos.isEmpty && f.grupos.isEmpty { return true }
            if f.grupos.contains(Self.sinExtension(l)) { return true }
            if let equipo, f.equipos.contains(equipo) { return true }
        }
        if equipo != nil { l = String(l.dropFirst(11)) }
        if l.hasPrefix("group.") { l = String(l.dropFirst(6)) }
        let carpeta = l
        let n = Self.normalizar((carpeta as NSString).deletingPathExtension)
        if n.count < 3 || Self.ignorar.contains(n) || nombresExactos.contains(n) { return true }

        if l.contains(".") && l.split(separator: ".").count >= 3 {
            // Parece un identificador de app (com.empresa.app).
            let id = Self.sinExtension(l)
            if bundleIDs.contains(id) { return true }
            // Mismo fabricante que una app instalada (com.microsoft.office con Word instalado): se respeta.
            if fabricantes.contains(id.split(separator: ".").prefix(2).joined(separator: ".")) { return true }
            for b in bundleIDs where id.hasPrefix(b + ".") || b.hasPrefix(id + ".") { return true }
            let partes = id.split(separator: ".").map { Self.normalizar(String($0)) }
            // com.empresa.app: coincide si «app» es una app instalada.
            if let ultima = partes.last, ultima.count >= 4, nombres.contains(ultima) { return true }
            return false
        }

        if nombres.contains(n) { return true }
        for nombre in nombres where nombre.count >= 4 {
            // «BraveSoftware» empieza por «brave»; «AndroidStudio» contiene «android».
            // Evitar falso positivo de variante «<nombre> IDE» (p. ej. «Antigravity IDE» frente a «Antigravity.app»)
            // cuando no existe ninguna app llamada «<nombre> IDE» (`nombres.contains(n)` / `nombre.contains(n)`).
            if n.count >= 4 && (nombre.contains(n) || (n.hasPrefix(nombre) && n != nombre + "ide")) { return true }
        }
        return false
    }

    /// Los identificadores de la app de Aplicaciones que se llama como esa carpeta («Claude» →
    /// com.anthropic.claudefordesktop): la dueña de ~/Library/Application Support/<carpeta> o de ~/Library/Logs/<carpeta>.
    /// Vacío si no hay ninguna (o si la carpeta ya es un identificador).
    func identificadores(deApp carpeta: String) -> [String] {
        (idsDeAplicaciones[Self.normalizar(carpeta)] ?? []).sorted()
    }

    /// Nombre visible de la app a la que pertenece una carpeta («com.brave.Browser» → «Brave Browser»).
    func nombreApp(para carpeta: String) -> String? {
        let l = Self.sinExtension(carpeta.lowercased())
        if let n = nombrePorID[l] { return n }
        for (id, n) in nombrePorID where l.hasPrefix(id + ".") || id.hasPrefix(l + ".") { return n }
        let n = Self.normalizar(carpeta)
        if let v = nombrePorNombre[n] { return v }
        if n.count >= 4 {
            for (k, v) in nombrePorNombre where k.count >= 4 && (k.hasPrefix(n) || n.hasPrefix(k)) { return v }
        }
        return nil
    }

    /// Si una carpeta («.ollama», «ollama») es sin duda de una herramienta instalada: un comando de la terminal o una app
    /// con su mismo nombre, sin parecidos. `estaInstalado` es más generosa porque decide lo contrario (si algo es un resto
    /// que se puede borrar); para dar algo por Seguro hace falta esta. Cuenta también la parte que va antes de un guion o
    /// un punto y el nombre sin su número de versión («.pnpm-store», «.vagrant.d» y «.ngrok2» son de pnpm, vagrant y
    /// ngrok; «pip» es de pip3). No valen los nombres genéricos («data», «logs»), los comandos del propio macOS («test»,
    /// «sync») ni el fabricante de una app (de «com.empresa.app», «empresa»): solo su nombre.
    func reconoce(carpetaOculta: String) -> Bool {
        let crudo = carpetaOculta.hasPrefix(".") ? String(carpetaOculta.dropFirst()) : carpetaOculta
        let base = crudo.split(whereSeparator: { $0 == "-" || $0 == "." || $0 == "_" }).first.map(String.init) ?? crudo
        var candidatos = Set([Self.normalizar(crudo), Self.normalizar(base)])
        for c in candidatos {
            let sinVersion = String(c.reversed().drop(while: \.isNumber).reversed())
            if !sinVersion.isEmpty { candidatos.insert(sinVersion) }
        }
        for n in candidatos where n.count >= 2 && !Self.ignorar.contains(n) {
            let delSistema = ["/bin", "/sbin", "/usr/bin", "/usr/sbin"].contains { FileManager.default.fileExists(atPath: "\($0)/\(n)") }
            if !delSistema && comandos.contains(n) { return true }
            // pip3, python3.12: el comando con su número de versión.
            if !delSistema && n.count >= 3 && comandos.contains(where: { $0.count > n.count && $0.hasPrefix(n) && $0.dropFirst(n.count).allSatisfy(\.isNumber) }) {
                return true
            }
            if n.count >= 3 && nombrePorNombre[n] != nil { return true }
        }
        return false
    }

    /// ¿Existe un comando con un nombre parecido al de la carpeta oculta?
    func comandoPara(carpetaOculta: String) -> String? {
        let n = Self.normalizar(carpetaOculta)
        guard n.count >= 3 else { return nil }
        if comandos.contains(n) { return n }
        let base = Self.normalizar(String(carpetaOculta.dropFirst().split(separator: "-").first ?? ""))
        if base.count >= 3, comandos.contains(base) { return base }
        return nil
    }

    /// Las carpetas compartidas («ubf8t346g9.office», «group.com.empresa.app») que declaran las firmas de las apps
    /// instaladas, en minúsculas: un contenedor compartido que no declara ninguna es de una app que ya no está. Vacío si
    /// no se pudo leer ninguna firma (entonces no se sabe de quién es nada).
    var gruposDeLasFirmas: Set<String> { firmas.datos.grupos }

    private static func sinExtension(_ s: String) -> String {
        for ext in [".plist", ".savedstate", ".binarycookies"] where s.hasSuffix(ext) { return String(s.dropLast(ext.count)) }
        return s
    }
}

/// Qué está funcionando ahora mismo: apps abiertas, programas, emuladores, Gradle y lo que tienen abierto.
struct Procesos {
    struct AppAbierta {
        let nombre: String
        let bundleID: String
        /// Una app normal, con ventanas y en el Dock (no un agente, un ayudante ni un servicio).
        var normal = true
        var pid: pid_t = 0
        /// Dónde está la app (para saber dentro de qué app va un ayudante).
        var url: URL? = nil
    }

    /// Un programa en marcha, con la ruta real de su ejecutable tal como la da el sistema (con sus espacios).
    struct Programa {
        let pid: pid_t
        let ruta: String
        /// Nombre del ejecutable, normalizado: «ChatGPT for Chrome» → «chatgptforchrome».
        let nombre: String
        /// Identificadores de las apps (.app) que lo contienen, en minúsculas.
        let ids: [String]
        /// Nombres normalizados de esas apps (el de la carpeta, CFBundleName y CFBundleExecutable).
        let nombresApp: Set<String>
        /// Para mostrar: la app que lo contiene («ChatGPT») o, si no sale de ninguna, el propio programa.
        let visible: String

        /// El programa de esa ruta, con las apps que lo contienen (`apps` guarda las ya leídas, para no repetirlas).
        init(pid: pid_t, ruta: String, apps: inout [String: InfoApp]) {
            var ids: [String] = []
            var nombresApp: Set<String> = []
            var visible = Rutas.nombre(ruta)
            for (i, app) in Procesos.appsQueContienen(ruta).enumerated() {
                let info = apps[app] ?? InfoApp(app)
                apps[app] = info
                if let id = info.id { ids.append(id) }
                nombresApp.formUnion(info.nombres)
                if i == 0 { visible = info.visible }   // la de fuera: «ChatGPT», no «Codex (Service)»
            }
            self.pid = pid
            self.ruta = ruta
            self.nombre = AppsInstaladas.normalizar(Rutas.nombre(ruta))
            self.ids = ids
            self.nombresApp = nombresApp
            self.visible = visible
        }
    }

    var apps: [AppAbierta] = []
    var programas: [Programa] = []
    /// Cada proceso (programa y argumentos), en minúsculas.
    var lineas: [String] = []
    /// El proceso de cada línea de `lineas` (mismo orden).
    var pidsDeLineas: [pid_t] = []
    /// `lineas` seguidas, cada una terminada en «\n» (en UTF-8), y dónde empieza cada una: buscar una ruta en todos los
    /// argumentos es una sola pasada por memoria, no una por línea (`mencionan`).
    private var todasLasLineas: [UInt8] = []
    private var inicios: [Int] = []
    var avds: Set<String> = []
    var simuladores: Set<String> = []
    /// Hay algún proceso de Gradle (un daemon o el wrapper descargando).
    var gradle = false
    /// Versiones de los daemons de Gradle en marcha («8.13»).
    var versionesGradle: Set<String> = []
    /// Hay algún proceso de Gradle cuya versión no se pudo leer: cuenta como si usara todas.
    var gradleSinVersion = false
    /// PIDs de daemons de Gradle y compilación Kotlin en segundo plano propiedad de tu usuario (para detenerlos con 1 clic si están ociosos).
    var pidsGradleDaemon: [pid_t] = []
    var identidadesGradle: [pid_t: IdentidadGradle] = [:]
    /// True si hay una compilación activa de Gradle/Android en marcha (wrapper, javac, aapt2, d8/r8).
    var gradleCompilando = false
    var abiertos = ArchivosAbiertos()
    /// El proceso que lanzó cada uno (su padre), para saber qué termina además al cerrar una app.
    var padres: [pid_t: pid_t] = [:]
    /// Proyectos abiertos en un editor de JetBrains que está funcionando (Android Studio, IntelliJ…): ruta en
    /// minúsculas → nombre del editor.
    var proyectosEnEditores: [String: String] = [:]
    /// Editores abiertos cuya lista de proyectos no se pudo leer: cualquier proyecto puede estar abierto en ellos.
    var editoresSinLeer: [String] = []
    /// Se pudo saber qué está funcionando. Si ps o el sistema (libproc) fallan es false: entonces no se puede
    /// asegurar que algo no esté en uso, y nada que dependa de eso se marca solo ni se borra.
    var fiable = true
    /// Se pudo preguntar a Xcode qué simuladores están encendidos.
    var simuladoresConocidos = true

    static func capturar() -> Procesos {
        var p = Procesos()
        for a in NSWorkspace.shared.runningApplications {
            guard let n = a.localizedName else { continue }
            p.apps.append(AppAbierta(nombre: n, bundleID: a.bundleIdentifier?.lowercased() ?? "",
                                     normal: a.activationPolicy == .regular, pid: a.processIdentifier, url: a.bundleURL))
        }

        // El nombre de cada programa sale de la ruta real de su ejecutable (proc_pidpath), no de ps:
        // ps no distingue los espacios del nombre («…/ChatGPT for Chrome») de los de los argumentos.
        let esRoot = geteuid() == 0
        let uid = getuid()
        var deTuUsuario: [pid_t] = []
        var nombres: [pid_t: String] = [:]
        var infoApps: [String: InfoApp] = [:]
        var terminales = Set<pid_t>()
        let pids = Self.todosLosPids()
        for pid in pids {
            guard let ruta = Self.ejecutable(de: pid) else { continue }
            let programa = Programa(pid: pid, ruta: ruta, apps: &infoApps)
            p.programas.append(programa)
            nombres[pid] = programa.visible
            if ArchivosAbiertos.terminales.contains(Rutas.nombre(ruta)) { terminales.insert(pid) }
            var info = proc_bsdshortinfo()
            let tam = Int32(MemoryLayout<proc_bsdshortinfo>.size)
            if proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, tam) == tam {
                p.padres[pid] = pid_t(bitPattern: info.pbsi_ppid)
                if esRoot || info.pbsi_uid == uid { deTuUsuario.append(pid) }
            }
        }
        // Lo que tienen abierto (como usuario normal solo los de tu usuario; como root, todos para no ignorar los del usuario de escritorio).
        p.abiertos = ArchivosAbiertos.capturar(pids: deTuUsuario, nombres: nombres, terminales: terminales, todos: true)
        // Si el sistema no da ni este mismo programa, la lista no sirve: no se sabe qué está en uso.
        if pids.isEmpty || !p.programas.contains(where: { $0.pid == getpid() }) || !p.abiertos.leidos { p.fiable = false }

        // Los argumentos (emulador, Gradle, rutas que se le pasan a un programa) siguen saliendo de ps.
        let ps = Shell.ejecutar("/bin/ps", ["-axww", "-o", "pid=,args="], limite: 10)
        if ps.estado != 0 || ps.salida.isEmpty { p.fiable = false }
        let conjuntoDeTuUsuario = Set(deTuUsuario)
        let java = Set(p.programas.lazy.filter { Rutas.nombre($0.ruta) == "java" }.map(\.pid))
        for linea in ps.salida.split(separator: "\n") {
            let recortada = linea.drop { $0 == " " }
            let pid = pid_t(recortada.prefix { $0.isNumber }) ?? 0
            let l = String(recortada.drop { $0.isNumber }.drop { $0 == " " })
            let minusculas = l.lowercased()
            p.lineas.append(minusculas)
            p.pidsDeLineas.append(pid)
            // Todas las líneas seguidas, para buscar rutas en los argumentos de una vez (`mencionan`). Las rutas que nombran
            // lo que lanza este mismo programa (el du que mide algo) y los que solo leen (du, find…) no son uso.
            p.inicios.append(p.todasLasLineas.count)
            if !ArchivosAbiertos.noEsUso(pid: pid) { p.todasLasLineas.append(contentsOf: minusculas.utf8) }
            p.todasLasLineas.append(10)   // «\n»
            if l.contains("qemu-system") || l.contains("/emulator ") {
                if let r = l.range(of: "-avd ") {
                    let resto = l[r.upperBound...]
                    if let nombre = resto.split(separator: " ").first { p.avds.insert(String(nombre)) }
                }
            }
            if conjuntoDeTuUsuario.contains(pid),
               minusculas.contains("/aapt2 ") || minusculas.contains("/javac ") || minusculas.contains("/kotlinc ")
               || minusculas.contains("com.android.tools.r8.") {
                p.gradleCompilando = true
            }
            if java.contains(pid), l.contains("org.gradle.") || l.contains("org.jetbrains.kotlin.daemon.KotlinCompileDaemon") {
                // Una coincidencia textual solo invita a inspeccionar la JVM. Nunca basta
                // para enviar una señal a un editor, agente o script que la mencione.
                guard let identidad = Self.identidadGradle(pid) else {
                    if JVMGradle.allCases.contains(where: { l.contains($0.rawValue) }) {
                        p.gradle = true
                        p.gradleSinVersion = true
                        p.gradleCompilando = true
                    }
                    continue
                }
                p.gradle = true
                if let v = Self.versionGradle(l) { p.versionesGradle.insert(v) } else { p.gradleSinVersion = true }
                if identidad.clase.daemon && conjuntoDeTuUsuario.contains(pid) {
                    p.pidsGradleDaemon.append(pid)
                    p.identidadesGradle[pid] = identidad
                } else {
                    p.gradleCompilando = true
                }
            }
        }

        // Sin simuladores no hay ninguno encendido: no se pregunta (arrancaría CoreSimulatorService para nada).
        let simctl = Self.hayAlgoParaSimctl()
            ? Shell.ejecutar("/usr/bin/xcrun", ["simctl", "list", "devices", "booted", "-j"], limite: 15)
            : (estado: 0, salida: #"{"devices":{}}"#)
        if let d = simctl.salida.data(using: .utf8),
           let raiz = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let porRuntime = raiz["devices"] as? [String: [[String: Any]]] {
            for lista in porRuntime.values {
                for dispositivo in lista where (dispositivo["state"] as? String) == "Booted" {
                    if let udid = dispositivo["udid"] as? String { p.simuladores.insert(udid) }
                }
            }
        } else {
            p.simuladoresConocidos = false
        }
        (p.proyectosEnEditores, p.editoresSinLeer) = Self.proyectosEnEditores(p)
        return p
    }

    /// Los editores de JetBrains apuntan sus proyectos recientes en options/recentProjects.xml, con opened="true" los
    /// que tienen abiertos (o tenían al cerrarse, para volver a abrirlos al arrancar). Solo cuentan los del editor que
    /// está funcionando ahora: cerrado, no tiene nada abierto.
    private static func proyectosEnEditores(_ p: Procesos) -> (abiertos: [String: String], sinLeer: [String]) {
        let familias: [(claves: [String], carpeta: String, prefijo: String)] = [
            (["com.google.android.studio"], "Library/Application Support/Google", "AndroidStudio"),
            (["com.jetbrains"], "Library/Application Support/JetBrains", ""),
        ]
        var abiertos: [String: String] = [:]
        var sinLeer: [String] = []
        for f in familias {
            guard let editor = p.appAbierta(f.claves) else { continue }
            for version in Rutas.hijos(Rutas.enHome(f.carpeta)) where version.lastPathComponent.hasPrefix(f.prefijo) {
                let lista = version.appendingPathComponent("options/recentProjects.xml")
                guard Rutas.existe(lista) else { continue }
                guard let texto = try? String(contentsOf: lista, encoding: .utf8) else {
                    sinLeer.append(editor)
                    continue
                }
                for ruta in proyectosAbiertos(en: texto) { abiertos[ruta.lowercased()] = editor }
            }
        }
        return (abiertos, sinLeer)
    }

    private static let patronProyectoReciente = try! NSRegularExpression(
        pattern: #"<entry key="([^"]+)">\s*<value>\s*<RecentProjectMetaInfo([^>]*)>"#)

    /// Las rutas de los proyectos con opened="true" de un recentProjects.xml.
    static func proyectosAbiertos(en texto: String) -> [String] {
        let entidades = [("&quot;", "\""), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")]
        return patronProyectoReciente.matches(in: texto, range: NSRange(texto.startIndex..., in: texto)).compactMap { m in
            guard let clave = Range(m.range(at: 1), in: texto), let atributos = Range(m.range(at: 2), in: texto),
                  texto[atributos].contains(#"opened="true""#) else { return nil }
            var ruta = String(texto[clave]).replacingOccurrences(of: "$USER_HOME$", with: Rutas.home.path)
            for (entidad, letra) in entidades { ruta = ruta.replacingOccurrences(of: entidad, with: letra) }
            return ruta
        }
    }

    /// Los candados que el emulador deja en su carpeta (hardware-qemu.ini.lock…) guardan el número del proceso que lo
    /// tiene encendido. Devuelve ese número si el proceso sigue vivo; si se apagó de golpe, el candado se queda pero
    /// el proceso ya no existe.
    static func candadoVivo(en carpeta: String) -> pid_t? {
        let fm = FileManager.default
        for n in (try? fm.contentsOfDirectory(atPath: carpeta)) ?? [] where n.hasSuffix(".lock") {
            let ruta = carpeta + "/" + n
            var texto = ""
            if let destino = try? fm.destinationOfSymbolicLink(atPath: ruta) {
                texto = destino   // algunas versiones lo guardan como enlace al número
            } else if Rutas.esCarpeta(URL(fileURLWithPath: ruta)) {
                texto = (try? String(contentsOfFile: ruta + "/pid", encoding: .utf8)) ?? ""
            } else if let datos = fm.contents(atPath: ruta) {
                texto = String(decoding: datos.prefix(64), as: UTF8.self)
            }
            let digitos = texto.drop { !$0.isNumber }.prefix { $0.isNumber }
            guard let pid = pid_t(digitos), pid > 0 else { continue }
            if kill(pid, 0) == 0 || errno == EPERM { return pid }
        }
        return nil
    }

    /// Una app (.app) que contiene programas en marcha: su identificador y sus nombres.
    struct InfoApp {
        let id: String?
        let nombres: Set<String>
        let visible: String

        init(_ ruta: String) {
            let b = Bundle(path: ruta)
            visible = (Rutas.nombre(ruta) as NSString).deletingPathExtension
            id = b?.bundleIdentifier?.lowercased()
            var n: Set<String> = [AppsInstaladas.normalizar(visible)]
            for clave in ["CFBundleName", "CFBundleDisplayName", "CFBundleExecutable"] {
                if let v = b?.infoDictionary?[clave] as? String { n.insert(AppsInstaladas.normalizar(v)) }
            }
            n.remove("")
            nombres = n
        }
    }

    static func todosLosPids() -> [pid_t] {
        let cuantos = proc_listallpids(nil, 0)
        guard cuantos > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(cuantos) + 64)
        let n = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return n > 0 ? pids.prefix(Int(n)).filter { $0 > 0 } : []
    }

    /// Ruta real del ejecutable de un proceso. Si el programa se actualizó mientras funcionaba, su ejecutable ya no
    /// está en el disco y el sistema no la da: entonces vale la ruta con la que se lanzó.
    private static func ejecutable(de pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
            return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }
        return rutaDeArranque(de: pid)
    }

    private static func datosDeArranque(de pid: pid_t) -> [UInt8]? {
        var maximo: Int32 = 0
        var tam = MemoryLayout<Int32>.size
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&mib, 2, &maximo, &tam, nil, 0) == 0, maximo > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: Int(maximo))
        tam = buf.count
        mib = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, &buf, &tam, nil, 0) == 0, tam > MemoryLayout<Int32>.size else { return nil }
        buf.removeSubrange(tam...)
        return buf
    }

    /// La ruta con la que se lanzó el proceso, detrás del número de argumentos.
    private static func rutaDeArranque(de pid: pid_t) -> String? {
        guard let buf = datosDeArranque(de: pid) else { return nil }
        let resto = buf.dropFirst(MemoryLayout<Int32>.size)
        let ruta = String(decoding: resto.prefix { $0 != 0 }, as: UTF8.self)
        return ruta.hasPrefix("/") ? ruta : nil
    }

    enum JVMGradle: String, CaseIterable, Sendable {
        case gradle = "org.gradle.launcher.daemon.bootstrap.GradleDaemon"
        case kotlin = "org.jetbrains.kotlin.daemon.KotlinCompileDaemon"
        case wrapper = "org.gradle.wrapper.GradleWrapperMain"
        case cliente = "org.gradle.launcher.GradleMain"
        case worker = "worker.org.gradle.process.internal.worker.GradleWorkerMain"
        var daemon: Bool { self == .gradle || self == .kotlin }
    }

    struct IdentidadGradle: Equatable, Sendable {
        let clase: JVMGradle
        let segundos: UInt64
        let microsegundos: UInt64
    }

    /// argv real, sin reconstruir argumentos con espacios a partir de ps ni
    /// interpretar variables de entorno como si fueran la clase principal.
    static func argumentosDeArranque(_ datos: [UInt8]) -> [String]? {
        guard datos.count > MemoryLayout<Int32>.size else { return nil }
        let cantidad = Int(datos.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard (1...4096).contains(cantidad),
              let fin = datos.dropFirst(MemoryLayout<Int32>.size).firstIndex(of: 0) else { return nil }
        var resto = datos[(fin + 1)...].drop { $0 == 0 }
        var args: [String] = []
        for _ in 0..<cantidad {
            guard let i = resto.firstIndex(of: 0), let valor = String(bytes: resto[..<i], encoding: .utf8) else { return nil }
            args.append(valor)
            resto = resto[(i + 1)...]
        }
        return args
    }

    static func claseGradle(ejecutable: String, argumentos: [String]) -> JVMGradle? {
        guard Rutas.nombre(ejecutable) == "java", let primero = argumentos.first, Rutas.nombre(primero) == "java" else { return nil }
        let conValor: Set<String> = ["-cp", "-classpath", "--class-path", "-p", "--module-path",
            "--add-opens", "--add-exports", "--add-modules", "--add-reads", "--patch-module",
            "--limit-modules", "--upgrade-module-path", "--enable-native-access"]
        var i = 1
        while i < argumentos.count {
            let arg = argumentos[i]
            if !arg.hasPrefix("-") { return JVMGradle(rawValue: arg) }
            if ["-jar", "-m", "--module", "--source", "--"].contains(arg) || arg.hasPrefix("--module=") { return nil }
            i += conValor.contains(arg) ? 2 : 1
        }
        return nil
    }

    /// Confirmar proceso real, propietario, clase Java y momento de arranque.
    /// Si el PID se recicla, su instante de inicio cambia aunque también sea Java.
    static func identidadGradle(_ pid: pid_t) -> IdentidadGradle? {
        guard pid > 1, pid != getpid() else { return nil }
        var info = proc_bsdinfo()
        let tam = Int32(MemoryLayout<proc_bsdinfo>.size)
        var ruta = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, tam) == tam,
              info.pbi_uid == getuid(), info.pbi_ruid == getuid(), info.pbi_start_tvsec > 0,
              proc_pidpath(pid, &ruta, UInt32(ruta.count)) > 0,
              let datos = datosDeArranque(de: pid), let args = argumentosDeArranque(datos),
              let clase = claseGradle(ejecutable: String(cString: ruta), argumentos: args) else { return nil }
        return IdentidadGradle(clase: clase, segundos: info.pbi_start_tvsec, microsegundos: info.pbi_start_tvusec)
    }

    /// Las apps que contienen un ejecutable, de fuera a dentro:
    /// «/Applications/ChatGPT.app/…/Codex (Service).app/Contents/MacOS/…» → las dos .app.
    fileprivate static func appsQueContienen(_ ruta: String) -> [String] {
        var r: [String] = []
        var actual = ""
        for parte in ruta.split(separator: "/") {
            actual += "/" + parte
            if parte.hasSuffix(".app") { r.append(actual) }
        }
        return r
    }

    private static let patronesGradle = [#"GradleDaemon (\d[\w.\-]*)"#, #"gradle-daemon-main-(\d[\w.\-]*?)\.jar"#,
                                         #"/gradle-(\d[\w.\-]*?)-(?:bin|all)/"#, #"/caches/(\d[\w.\-]*?)/"#]
        .map { try! NSRegularExpression(pattern: $0) }

    /// La versión de Gradle de un proceso: el daemon la recibe como argumento («…GradleDaemon 8.13») y la
    /// lleva en las rutas de su distribución («gradle-8.13-bin», «gradle-daemon-main-8.13.jar»).
    static func versionGradle(_ linea: String) -> String? {
        let rango = NSRange(linea.startIndex..., in: linea)
        for patron in patronesGradle {
            if let m = patron.firstMatch(in: linea, range: rango), let r = Range(m.range(at: 1), in: linea) {
                return String(linea[r])
            }
        }
        return nil
    }

    func estaEnUso(_ u: EnUso) -> Bool { quienUsa(u) != nil }

    /// Quién usa algo ahora mismo (para explicarlo), o nil si nada lo usa.
    func quienUsa(_ u: EnUso) -> String? {
        switch u {
        case .app(_, let claves): return appAbierta(claves)
        case .emulador(let avd, let carpeta):
            if avds.contains(avd) { return u.descripcion }
            guard let carpeta else { return nil }
            // Un candado de un proceso vivo: encendido, salvo que ese número sea ya de otro programa.
            if let pid = Self.candadoVivo(en: carpeta) {
                let nombre = programas.first { $0.pid == pid }?.nombre
                if nombre.map({ $0.contains("qemu") || $0.contains("emulator") }) ?? true { return u.descripcion }
            }
            return abiertos.hayAbierto(dentroDe: carpeta)
        case .simulador(let udid):
            if simuladores.contains(udid) { return u.descripcion }
            // Si Xcode no contestó, no se sabe si está encendido: mejor no tocarlo.
            return simuladoresConocidos ? nil : u.descripcion
        case .gradle: return gradle ? "Gradle" : nil
        case .gradleVersion(let v):
            if versionesGradle.contains(v) { return "Gradle \(v)" }
            if gradleSinVersion { return "Gradle" }
            // Un programa (Android Studio, el daemon de Kotlin…) con archivos de esa versión abiertos.
            let suyas = [".gradle/caches/\(v)", ".gradle/wrapper/dists/gradle-\(v)-bin", ".gradle/wrapper/dists/gradle-\(v)-all"]
            return suyas.lazy.compactMap { abiertos.hayAbierto(dentroDe: Rutas.enHome($0).path) }.first
        case .proceso(let nombre, let patron):
            let p = patron.lowercased()
            return lineas.contains { $0.contains(p) } ? nombre : nil
        case .rutas(_, let raiz): return usando(raiz)
        case .programas(_, let ejecutables):
            let buscados = Set(ejecutables.map { $0.lowercased() })
            return programas.first { buscados.contains(Rutas.nombre($0.ruta).lowercased()) }?.visible
        case .proyecto(_, let raiz):
            // Una terminal o un agente de la terminal abiertos en la carpeta del proyecto no lo usan: lo que lancen sí
            // (es otro programa, con su carpeta y sus archivos). Si trabajan dentro de lo que se borra, lo ve la
            // comprobación de las rutas del elemento (`quienUsa(_ el:)`).
            if let quien = usando(raiz, terminales: false) { return quien }
            if let editor = editoresSinLeer.first { return editor }
            // Abierto en el editor: el mismo proyecto, uno que lo contiene o una parte de él (un módulo).
            let r = raiz.lowercased()
            return proyectosEnEditores.first { p, _ in r == p || r.hasPrefix(p + "/") || p.hasPrefix(r + "/") }?.value
        case .carpetaTemporal(_, let raiz):
            if let quien = usando(raiz) { return quien }
            // Un servidor o un script que guardó su número en un .pid y sigue vivo, aunque ahora no tenga nada abierto.
            guard let pid = Self.pidVivo(en: raiz) else { return nil }
            return programas.first { $0.pid == pid }?.visible ?? "Un programa (proceso \(pid))"
        case .appInstalada(_, let id, let ruta):
            // Abierta (ella o algo suyo con su identificador), algo que se ejecuta desde dentro o tiene algo suyo
            // abierto, o un actualizador trabajando (puede estar a punto de reemplazarla).
            if !id.isEmpty, let quien = appAbierta([id]) { return quien }
            if let quien = usando(ruta) { return quien }
            return actualizadorEnMarcha(id: id, ruta: ruta)
        }
    }

    /// Nombres (normalizados) de los programas con los que las apps se actualizan solas: Squirrel (ShipIt, de las apps
    /// de Electron), Sparkle (Autoupdate, Updater), Microsoft AutoUpdate y los de Google y Brave.
    static let actualizadores: Set<String> = ["shipit", "autoupdate", "updater", "microsoftautoupdate",
                                              "microsoftupdateassistant", "googleupdater", "googlesoftwareupdateagent",
                                              "ksinstall", "braveupdater", "bravesoftwareupdateagent"]

    /// Un actualizador que puede estar actualizando la app de identificador `id` que está en `ruta`, si hay alguno
    /// funcionando (por su nombre, por salir de Sparkle o de Squirrel, o el de los editores de JetBrains). Cuenta si dice
    /// en sus argumentos qué app actualiza y es esta (ShipIt recibe «<id>.ShipIt», Sparkle la ruta de la app), o si no dice
    /// ninguna (no se sabe cuál va a reemplazar). Los que nombran otra app no cuentan: el ShipIt de Claude que espera a
    /// que Claude se cierre no impide comprimir Android Studio. Los que se ejecutan desde dentro de la app ya los ve
    /// `usando`.
    func actualizadorEnMarcha(id: String, ruta: String) -> String? {
        let suyo = id.lowercased()
        let suRuta = ruta.lowercased()
        func esPara(_ argumentos: String) -> Bool {
            if (!suyo.isEmpty && argumentos.contains(suyo)) || (!suRuta.isEmpty && argumentos.contains(suRuta)) { return true }
            // Si nombra otra app (una .app o un «….shipit»), es para esa.
            return !argumentos.contains(".app") && !argumentos.contains(".shipit")
        }
        for p in programas where !p.ruta.hasPrefix("/System/") && !p.ruta.hasPrefix("/usr/") {
            guard Self.actualizadores.contains(p.nombre) || p.ruta.contains("/Sparkle.framework/")
                    || p.ruta.contains("/org.sparkle-project.Sparkle/") || p.ruta.contains("/Squirrel.framework/") else { continue }
            // Sus argumentos, sin la ruta del propio programa (que puede ser de otra .app).
            let linea = pidsDeLineas.firstIndex(of: p.pid).map { lineas[$0] } ?? ""
            let programa = p.ruta.lowercased()
            let argumentos = linea.hasPrefix(programa) ? String(linea.dropFirst(programa.count)) : linea
            if esPara(argumentos) { return "\(p.visible) (actualizando una app)" }
        }
        for (i, linea) in lineas.enumerated() where linea.contains("com.intellij.updater") {
            let argumentos = linea.components(separatedBy: "com.intellij.updater").dropFirst().joined()
            if esPara(argumentos) {
                return (i < pidsDeLineas.count ? programas.first { $0.pid == pidsDeLineas[i] }?.visible : nil) ?? "El actualizador de JetBrains"
            }
        }
        return nil
    }

    /// Si `ruta` (un archivo *.pid, o una carpeta con alguno dentro) guarda el número de un proceso que sigue vivo,
    /// ese número. Recorre como mucho `maximo` entradas: si hay más, lo que no se miró no cuenta.
    static func pidVivo(en ruta: String, maximo: Int = 20_000) -> pid_t? {
        var st = stat()
        guard lstat(ruta, &st) == 0 else { return nil }
        if (st.st_mode & S_IFMT) == S_IFREG { return ruta.hasSuffix(".pid") ? numeroVivo(enArchivo: ruta) : nil }
        guard (st.st_mode & S_IFMT) == S_IFDIR, let rutaC = strdup(ruta) else { return nil }
        defer { free(rutaC) }
        var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
        guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return nil }
        defer { fts_close(fts) }
        var vistos = 0
        while let e = fts_read(fts), vistos < maximo {
            vistos += 1
            guard Int32(e.pointee.fts_info) == FTS_F else { continue }
            let p = String(cString: e.pointee.fts_path)
            if p.hasSuffix(".pid"), let pid = numeroVivo(enArchivo: p) { return pid }
        }
        return nil
    }

    /// El número de proceso que guarda un archivo *.pid (las primeras cifras), si ese proceso sigue vivo.
    static func numeroVivo(enArchivo ruta: String) -> pid_t? {
        guard let datos = FileManager.default.contents(atPath: ruta) else { return nil }
        let texto = String(decoding: datos.prefix(64), as: UTF8.self)
        let digitos = texto.drop { !$0.isNumber }.prefix { $0.isNumber }
        guard let pid = pid_t(digitos), pid > 0 else { return nil }
        return kill(pid, 0) == 0 || errno == EPERM ? pid : nil
    }

    /// Quién usa un elemento: lo que dice su `enUso`, una app con ventana que ahora usa lo que al analizar solo usaba algo
    /// sin ventana (`sinVentana`) o cualquier programa que tenga abierto algo de sus rutas.
    func quienUsa(_ el: Elemento) -> String? {
        if let uso = el.enUso, let quien = quienUsa(uso) { return quien }
        if case .comprimir(let c) = el.accion, let programa = c.programaMaximo, !programa.sinActividad(self) {
            return "OpenBot o Electron"
        }
        // Los archivos quietos de la caché de un servicio se ofrecen porque no la usaba ninguna app con ventana: si ahora
        // la usa una, está en uso, como la caché de cualquier app abierta («Cerrar y limpiar»).
        if let quien = el.sinVentana.lazy.compactMap({ conVentana($0) }).first { return quien }
        return abiertos.hayAbierto(dentroDe: el.rutasVigiladas)
    }

    /// La app con ventana que usa ahora lo que al analizar solo usaba algo sin ventana: alguna de las que casan con sus
    /// claves tiene ventana (o va dentro de una que la tiene), o una app con ventana tiene algo abierto en sus carpetas. Su
    /// nombre, o nil si sigue sin usarlo ninguna.
    func conVentana(_ s: UsoSinVentana) -> String? {
        if let nombre = nombreConVentana(s.claves) { return nombre }
        for u in s.raices {
            for pid in abiertos.procesos(dentroDe: u.path).sorted() {
                if let id = appConVentana(pid: pid) { return nombresDeApps([id]).first ?? id }
            }
        }
        return nil
    }

    /// Quién está usando una carpeta o un archivo: un programa que se ejecuta desde ahí, que tiene algo abierto o
    /// cargado de ahí, que trabaja dentro (su carpeta actual) o que la recibió al arrancar («python3 /tmp/x/a.py»). Con
    /// `terminales` false no cuenta la carpeta de trabajo de las terminales y los agentes de la terminal (ver
    /// `ArchivosAbiertos.hayAbierto(dentroDe:terminales:)`).
    func usando(_ ruta: String, terminales: Bool = true) -> String? {
        let formas = ArchivosAbiertos.formas(ruta)
        let carpetas = formas.map { $0 + "/" }
        if let p = programas.first(where: { p in formas.contains(p.ruta) || carpetas.contains { p.ruta.hasPrefix($0) } }) {
            return p.visible
        }
        if let quien = abiertos.hayAbierto(dentroDe: ruta, terminales: terminales) { return quien }
        // ps da los argumentos tal como se escribieron: con /tmp o con /private/tmp.
        var buscadas = formas.map { $0.lowercased() }
        for f in buscadas where f.hasPrefix("/private/tmp/") || f.hasPrefix("/private/var/") { buscadas.append(String(f.dropFirst(8))) }
        guard let i = mencionan(buscadas) else { return nil }
        let pid = i < pidsDeLineas.count ? pidsDeLineas[i] : 0
        return programas.first { $0.pid == pid }?.visible ?? String(lineas[i].split(separator: " ").first ?? "un programa")
    }

    /// La primera línea de `lineas` en la que aparece alguna de esas rutas seguida de «/», de un espacio o al final de la
    /// línea (la ruta misma o algo de dentro). Una búsqueda en memoria (memmem) por cada forma de escribirla, en vez de
    /// mirar línea por línea: se pregunta cientos de veces en cada análisis.
    private func mencionan(_ buscadas: [String]) -> Int? {
        guard !todasLasLineas.isEmpty else { return nil }
        var primera: Int?
        // Se compara byte a byte: cada ruta, también con sus letras con tilde escritas de las dos formas (é o e + ´).
        let formas = Set(buscadas.flatMap { [$0, $0.precomposedStringWithCanonicalMapping, $0.decomposedStringWithCanonicalMapping] })
        todasLasLineas.withUnsafeBytes { pajar in
            guard let base = pajar.baseAddress else { return }
            for ruta in formas {
                for final in ["/", " ", "\n"] {
                    let aguja = Array((ruta + final).utf8)
                    guard let p = aguja.withUnsafeBytes({ memmem(base, pajar.count, $0.baseAddress, $0.count) }) else { continue }
                    let posicion = base.distance(to: UnsafeRawPointer(p))
                    // La línea que contiene esa posición: la última que empieza antes o en ella.
                    var (bajo, alto) = (0, inicios.count - 1)
                    while bajo < alto {
                        let medio = (bajo + alto + 1) / 2
                        if inicios[medio] <= posicion { bajo = medio } else { alto = medio - 1 }
                    }
                    primera = min(primera ?? bajo, bajo)
                }
            }
        }
        return primera
    }

    /// Nombre de la app (o servicio) abierta que coincide con alguna clave.
    func appAbierta(_ claves: [String]) -> String? {
        coincidencias(claves, todas: false).first.map { $0.app?.nombre ?? $0.programa?.visible ?? "" }
    }

    /// Lo que está funcionando y coincide con alguna clave, en orden: primero las apps (las de NSWorkspace, con ventana o
    /// sin ella), luego los programas que salen de una app que casa y los programas sueltos con ese nombre exacto. Con
    /// `todas` false se para en la primera.
    private func coincidencias(_ claves: [String], todas: Bool) -> [(app: AppAbierta?, programa: Programa?)] {
        let ids = claves.map { $0.lowercased() }.filter { $0.contains(".") }
        // Con un identificador de verdad (com.empresa.app), un programa que va dentro de una app con identificador solo
        // cuenta si casa por él: Claude Code (claude.app, com.anthropic.claude-code) no es Claude
        // (com.anthropic.claudefordesktop), aunque los dos se llamen «Claude». Por el nombre, solo si no hay con qué comparar.
        let conIdentificador = ids.contains { $0.split(separator: ".").count >= 3 }
        // Nombres cortos (Arc) solo cuentan si son exactamente iguales.
        let nombres = Set(claves.map(AppsInstaladas.normalizar).filter { $0.count >= 3 })
        func mismoID(_ id: String) -> Bool {
            !id.isEmpty && ids.contains { id == $0 || id.hasPrefix($0 + ".") || $0.hasPrefix(id + ".") }
        }
        // Las apps con ventana también cuentan si su nombre empieza por la clave («Android Studio Preview»).
        func mismoNombre(_ n: String, normal: Bool) -> Bool {
            nombres.contains { n == $0 || (normal && $0.count >= 4 && n.hasPrefix($0)) }
        }
        var r: [(app: AppAbierta?, programa: Programa?)] = []
        for a in apps where mismoID(a.bundleID) || mismoNombre(AppsInstaladas.normalizar(a.nombre), normal: a.normal) {
            r.append((a, nil))
            if !todas { return r }
        }
        // Servicios sin ventana (agentes, ayudantes): por la app que los contiene, comparando su identificador o su
        // nombre exacto. Los programas sueltos, por su nombre exacto: el ayudante «ChatGPT for Chrome» no es ChatGPT.
        for p in programas {
            let porNombre = (!conIdentificador || p.ids.isEmpty)
                && (!p.nombresApp.isDisjoint(with: nombres) || (p.ids.isEmpty && nombres.contains(p.nombre)))
            if p.ids.contains(where: mismoID) || porNombre {
                r.append((nil, p))
                if !todas { return r }
            }
        }
        return r
    }

    /// Las apps con ventana (como Brave) que hay detrás de lo que coincide con esas claves: la propia app o la que
    /// contiene un ayudante que coincide. nil si nada coincide o si algo de lo que coincide no es de una app que se pueda
    /// cerrar así (un servicio o un programa suelto): cerrar la app no lo liberaría.
    func appsQueCierran(_ claves: [String]) -> Set<String>? {
        var r = Set<String>()
        for c in coincidencias(claves, todas: true) {
            if let a = c.app {
                guard let id = a.normal ? a.bundleID : a.url.flatMap({ appConVentana(contiene: $0.path) }) else { return nil }
                r.insert(id)
            } else if let p = c.programa {
                guard let id = appConVentana(pid: p.pid) else { return nil }
                r.insert(id)
            }
        }
        return r.isEmpty ? nil : r
    }

    /// Alguna de las apps o programas que coinciden con esas claves es (o va dentro de) una app con ventana que está
    /// abierta: se puede cerrar con «Cerrar y limpiar». Lo contrario de un servicio de macOS, que siempre está en marcha.
    func algunaConVentana(_ claves: [String]) -> Bool { nombreConVentana(claves) != nil }

    /// El nombre de la primera app con ventana abierta que hay detrás de lo que coincide con esas claves (ver
    /// `algunaConVentana`): la propia app, o la que contiene el ayudante o el programa que coincide.
    func nombreConVentana(_ claves: [String]) -> String? {
        for c in coincidencias(claves, todas: true) {
            if let a = c.app {
                if a.normal { return a.nombre }
                if let id = a.url.flatMap({ appConVentana(contiene: $0.path) }) { return nombresDeApps([id]).first ?? id }
            } else if let p = c.programa, let id = appConVentana(pid: p.pid) {
                return nombresDeApps([id]).first ?? id
            }
        }
        return nil
    }

    /// El identificador de la app con ventana que está abierta y a la que pertenece ese proceso (ella misma, o la .app de
    /// fuera que contiene su programa), si la hay.
    func appConVentana(pid: pid_t) -> String? {
        if let a = apps.first(where: { $0.pid == pid && $0.normal && !$0.bundleID.isEmpty }) { return a.bundleID }
        if let p = programas.first(where: { $0.pid == pid }), let id = appConVentana(contiene: p.ruta) { return id }
        // Si un subproceso auxiliar (p. ej. el daemon de node que lanza ChatGPT/Codex) pertenece a una app con ventana
        // abierta (sin pasar por una terminal), atribuirlo a su app padre para que «Cerrar y limpiar» lo reconozca.
        var actual = padres[pid] ?? 0
        var pasos = 0
        while actual > 1 && pasos < 8 {
            if let prog = programas.first(where: { $0.pid == actual }),
               ArchivosAbiertos.terminales.contains(Rutas.nombre(prog.ruta)) {
                return nil
            }
            if let a = apps.first(where: { $0.pid == actual && $0.normal && !$0.bundleID.isEmpty }) {
                return a.bundleID
            }
            actual = padres[actual] ?? 0
            pasos += 1
        }
        return nil
    }

    /// La app con ventana abierta que contiene esa ruta (la .app de más fuera que tenga identificador).
    private func appConVentana(contiene ruta: String) -> String? {
        for app in Self.appsQueContienen(ruta) {
            guard let id = Bundle(path: app)?.bundleIdentifier?.lowercased() else { continue }
            return apps.contains { $0.normal && $0.bundleID == id } ? id : nil
        }
        return nil
    }
}

/// Lo que tus programas tienen abierto ahora mismo, leído del sistema (libproc): sus archivos abiertos, la carpeta en
/// la que trabaja cada uno, los sockets con ruta en los que escuchan (o a los que están conectados) y los programas y
/// librerías que tienen cargados. Solo se ven los procesos de tu usuario, que son los únicos que pueden tener abiertos
/// tus archivos.
struct ArchivosAbiertos {
    /// Cada ruta abierta y cada carpeta que contiene algo abierto → un proceso que la usa.
    private var usadas: [String: pid_t] = [:]
    /// Lo mismo, solo con las carpetas de trabajo de las terminales y los agentes de la terminal (`terminales`): cuentan
    /// como uso de lo que hay en esa carpeta, pero no del proyecto que la contiene (ver `hayAbierto(dentroDe:terminales:)`).
    private var deTerminales: [String: pid_t] = [:]
    /// Como `usadas` y `deTerminales`, con todos los procesos que usan cada ruta, no solo el primero que se vio: una app
    /// con ventana y un servicio pueden tener abierto algo de la misma carpeta (ver `procesos(dentroDe:)`). Solo si se
    /// capturó con `todos` (lo hace `Procesos.capturar`; `ahora()`, que se mira muchas veces al comprimir, no).
    private var pidsDeUsadas: [String: Set<pid_t>] = [:]
    private var pidsDeTerminales: [String: Set<pid_t>] = [:]
    private var conTodos = false
    /// Nombre para mostrar de cada proceso.
    private var nombres: [pid_t: String] = [:]
    /// Se pudieron leer (como mínimo los de este mismo programa, que siempre tiene algo abierto).
    private(set) var leidos = false
    /// Cuántas rutas abiertas distintas hay (para el diagnóstico).
    private(set) var cuantas = 0

    /// Programas que esperan órdenes en una carpeta sin usar lo que hay en ella: las terminales (zsh, bash…) y los
    /// agentes de la terminal (claude, codex…), por el nombre exacto de su ejecutable. Lo que compilen o ejecuten arranca
    /// como otro programa, con su propia carpeta de trabajo y sus propios archivos abiertos, y eso sí cuenta.
    static let terminales: Set<String> = ["zsh", "bash", "sh", "fish", "tcsh", "csh", "ksh", "dash", "login", "tmux", "screen",
                                          "claude", "codex", "disclaimer", "cursor-agent", "gemini"]

    /// Programas que solo leen lo que recorren: du y find (miden o buscan) y los de Spotlight (indexan). Que tengan abierta
    /// una carpeta o trabajen en ella no es usarla: borrarla no les rompe nada ni pierde nada tuyo.
    static let lectores: Set<String> = ["du", "find", "mdworker", "mdworker_shared", "mds_stores"]

    /// Lo que no cuenta como uso: lo que lanza este mismo programa (du, ps…; el du que mide algo mientras se mira qué está
    /// abierto heredaba la carpeta desde la que se abrió el diagnóstico) y los que solo leen (`lectores`).
    static func noEsUso(pid: pid_t) -> Bool {
        var info = proc_bsdshortinfo()
        let t = tam(proc_bsdshortinfo.self)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, t) == t else { return false }
        return pid_t(bitPattern: info.pbsi_ppid) == getpid() || lectores.contains(texto(info.pbsi_comm))
    }

    /// Lee lo que tienen abierto esos procesos, menos este mismo programa (que recorre el disco al analizar). De los de
    /// `terminales` (sus números), su carpeta de trabajo se anota aparte. Con `todos`, también todos los procesos de cada
    /// ruta (`procesos(dentroDe:)`).
    static func capturar(pids: [pid_t], nombres: [pid_t: String], terminales: Set<pid_t> = [],
                         todos: Bool = false) -> ArchivosAbiertos {
        let propio = getpid()
        let leidos = !rutas(de: propio).abiertas.isEmpty
        var a = indexar(pids: pids, nombres: nombres, terminales: terminales, todos: todos) { pid in
            guard pid != propio, !noEsUso(pid: pid) else { return nil }
            return rutas(de: pid)
        }
        a.leidos = leidos
        return a
    }

    /// Si un proceso espera en una tubería y otro tiene código del proyecto
    /// cargado, mostrar el segundo. Ambos siguen bloqueando las mismas rutas.
    static func indexar(pids: [pid_t], nombres: [pid_t: String], terminales: Set<pid_t>, todos: Bool,
                        consultar: (pid_t) -> (trabajo: String?, abiertas: [String])?) -> ArchivosAbiertos {
        var a = ArchivosAbiertos()
        a.nombres = nombres
        a.conTodos = todos
        var carpetas: [(pid_t, String)] = []
        for pid in pids {
            guard let r = consultar(pid) else { continue }
            for ruta in r.abiertas {
                Self.registrar(ruta, pid, en: &a.usadas, todos: &a.pidsDeUsadas, conTodos: todos, cuantas: &a.cuantas)
            }
            if let cwd = r.trabajo { carpetas.append((pid, cwd)) }
        }
        for (pid, cwd) in carpetas {
            if terminales.contains(pid) {
                Self.registrar(cwd, pid, en: &a.deTerminales, todos: &a.pidsDeTerminales, conTodos: todos, cuantas: &a.cuantas)
            } else {
                Self.registrar(cwd, pid, en: &a.usadas, todos: &a.pidsDeUsadas, conTodos: todos, cuantas: &a.cuantas)
            }
        }
        return a
    }

    /// Lo que tienen abierto ahora mismo los procesos de tu usuario (o de todos los usuarios cuando se ejecuta como root),
    /// sin el resto de `Procesos.capturar` (apps, ps, simuladores): para mirarlo varias veces seguidas, como antes y después
    /// de cada lote al comprimir.
    static func ahora() -> ArchivosAbiertos {
        let esRoot = geteuid() == 0
        let uid = getuid()
        var pids: [pid_t] = []
        var nombres: [pid_t: String] = [:]
        var deTerminal = Set<pid_t>()
        for pid in Procesos.todosLosPids() {
            var info = proc_bsdshortinfo()
            let t = tam(proc_bsdshortinfo.self)
            guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, t) == t, (esRoot || info.pbsi_uid == uid) else { continue }
            pids.append(pid)
            let nombre = texto(info.pbsi_comm)
            nombres[pid] = nombre
            if terminales.contains(nombre) { deTerminal.insert(pid) }
        }
        return capturar(pids: pids, nombres: nombres, terminales: deTerminal)
    }

    /// El programa que tiene abierta esa ruta o algo dentro de ella (un archivo, su carpeta de trabajo, una
    /// librería cargada), si hay alguno. Con `terminales` false no cuentan las carpetas de trabajo de las terminales y los
    /// agentes de la terminal: una terminal abierta en la carpeta de un proyecto no usa sus intermedios ni sus
    /// dependencias (lo que lance sí cuenta, porque es otro programa).
    func hayAbierto(dentroDe ruta: String, terminales: Bool = true) -> String? {
        guard !usadas.isEmpty || !deTerminales.isEmpty else { return nil }
        let formas = Self.formas(ruta)
        for forma in formas {
            if let pid = usadas[forma] { return nombres[pid] ?? "Un programa (proceso \(pid))" }
        }
        guard terminales else { return nil }
        for forma in formas {
            if let pid = deTerminales[forma] { return nombres[pid] ?? "Un programa (proceso \(pid))" }
        }
        return nil
    }

    func hayAbierto(dentroDe rutas: [URL]) -> String? {
        rutas.lazy.compactMap { hayAbierto(dentroDe: $0.path) }.first
    }

    /// Como `hayAbierto(dentroDe:)`, pero el número del proceso (para saber de qué app es).
    func proceso(dentroDe ruta: String) -> pid_t? {
        guard !usadas.isEmpty || !deTerminales.isEmpty else { return nil }
        let formas = Self.formas(ruta)
        return formas.lazy.compactMap { usadas[$0] }.first ?? formas.lazy.compactMap { deTerminales[$0] }.first
    }

    /// Todos los procesos que tienen abierta esa ruta o algo dentro de ella (también las carpetas de trabajo de las
    /// terminales), no solo el primero que se vio como `proceso(dentroDe:)`: para saber si alguno es de una app con ventana.
    /// Si no se capturó con `todos`, solo ese primero.
    func procesos(dentroDe ruta: String, terminales: Bool = true) -> Set<pid_t> {
        guard conTodos else {
            let primero = terminales ? proceso(dentroDe: ruta) : Self.formas(ruta).compactMap { usadas[$0] }.first
            return primero.map { [$0] } ?? []
        }
        guard !pidsDeUsadas.isEmpty || !pidsDeTerminales.isEmpty else { return [] }
        return Self.formas(ruta).reduce(into: Set<pid_t>()) { r, forma in
            r.formUnion(pidsDeUsadas[forma] ?? [])
            if terminales { r.formUnion(pidsDeTerminales[forma] ?? []) }
        }
    }

    /// Como `hayAbierto(dentroDe:)`, para una ruta que ya es real (sin enlaces en sus carpetas): no la normaliza, así
    /// que sirve para mirar miles de archivos de una misma carpeta.
    func hayAbierto(rutaReal ruta: String) -> String? {
        usadas[ruta].map { nombres[$0] ?? "Un programa (proceso \($0))" }
    }

    /// La ruta tal cual y con su carpeta sin enlaces («/tmp/x» → «/private/tmp/x»), que es como la da el sistema.
    /// El último nombre no se resuelve: un enlace es un archivo aparte de aquello a lo que apunta.
    static func formas(_ ruta: String) -> [String] {
        let limpia = ruta.count > 1 && ruta.hasSuffix("/") ? String(ruta.dropLast()) : ruta
        var r = [limpia]
        guard let real = realpath(Rutas.padre(limpia), nil) else { return r }
        defer { free(real) }
        let padre = String(cString: real)
        let otra = (padre == "/" ? "" : padre) + "/" + Rutas.nombre(limpia)
        if otra != limpia { r.append(otra) }
        return r
    }

    /// Anota la ruta y todas las carpetas que la contienen en `usadas`, con el primer proceso que se vio en cada una (sube
    /// hasta encontrar una ya anotada). Con `conTodos`, también todos los procesos en `todos`: sube hasta una carpeta en la
    /// que ese proceso ya estaba (entonces ya lo está en todas las de encima, y en `usadas` todas tienen alguno).
    private static func registrar(_ ruta: String, _ pid: pid_t, en usadas: inout [String: pid_t],
                                  todos: inout [String: Set<pid_t>], conTodos: Bool, cuantas: inout Int) {
        guard ruta.hasPrefix("/"), ruta.count > 1, !delSistema.contains(where: { ruta.hasPrefix($0) }) else { return }
        if usadas[ruta] == nil { cuantas += 1 }
        var actual = ruta
        if conTodos {
            while actual.count > 1, todos[actual, default: []].insert(pid).inserted {
                if usadas[actual] == nil { usadas[actual] = pid }
                actual = Rutas.padre(actual)
            }
            return
        }
        while actual.count > 1, usadas[actual] == nil {
            usadas[actual] = pid
            actual = Rutas.padre(actual)
        }
    }

    /// Lo del sistema no es de nadie a quien limpiar: no hace falta anotarlo.
    private static let delSistema = ["/System/", "/usr/", "/dev/", "/bin/", "/sbin/"]

    private static func tam<T>(_: T.Type) -> Int32 { Int32(MemoryLayout<T>.size) }

    /// Texto de una ruta de libproc (un arreglo fijo de caracteres terminado en cero).
    private static func texto<T>(_ tupla: T) -> String {
        withUnsafeBytes(of: tupla) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// PROC_PIDREGIONPATHINFO2 (22): como la pública PROC_PIDREGIONPATHINFO, pero salta las regiones de memoria que
    /// no vienen de un archivo, así que tarda menos de la mitad. No está en la cabecera pública (lsof la usa):
    /// si el sistema no la acepta, se usa la pública.
    private static let saborRegiones: Int32 = {
        var r = proc_regionwithpathinfo()
        let t = tam(proc_regionwithpathinfo.self)
        return proc_pidinfo(getpid(), 22, 0, &r, t) == t ? 22 : PROC_PIDREGIONPATHINFO
    }()

    /// Todo lo que un proceso tiene abierto: su carpeta de trabajo (aparte), sus archivos, sus sockets con ruta y lo que
    /// tiene cargado en memoria. Las carpetas y archivos abiertos solo para recibir avisos de cambios (O_EVTONLY: así
    /// vigilan una carpeta muchos servicios del sistema) no cuentan: no leen ni escriben nada, ni retienen espacio.
    private static func rutas(de pid: pid_t) -> (trabajo: String?, abiertas: [String]) {
        var r: [String] = []
        var trabajo: String?
        var cwd = proc_vnodepathinfo()
        if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &cwd, tam(proc_vnodepathinfo.self)) == tam(proc_vnodepathinfo.self) {
            trabajo = texto(cwd.pvi_cdir.vip_path)
        }
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        if bytes > 0 {
            let paso = MemoryLayout<proc_fdinfo>.stride
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / paso + 32)
            let leidos = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
            for f in fds.prefix(max(0, Int(leidos)) / paso) {
                if f.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                    var info = vnode_fdinfowithpath()
                    if proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, tam(vnode_fdinfowithpath.self)) == tam(vnode_fdinfowithpath.self),
                       info.pfi.fi_openflags & UInt32(O_EVTONLY) == 0 {
                        r.append(texto(info.pvip.vip_path))
                    }
                } else if f.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                    // Un socket de dominio Unix (un servidor que escucha en «/tmp/x/servidor.sock», o un cliente
                    // conectado a él): el archivo del socket está en uso mientras el proceso viva.
                    var info = socket_fdinfo()
                    guard proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDSOCKETINFO, &info, tam(socket_fdinfo.self)) == tam(socket_fdinfo.self),
                          info.psi.soi_kind == Int32(SOCKINFO_UN) else { continue }
                    let un = info.psi.soi_proto.pri_un
                    for ruta in [texto(un.unsi_addr.ua_sun.sun_path), texto(un.unsi_caddr.ua_sun.sun_path)] where ruta.hasPrefix("/") {
                        // Se guarda como lo escribió el programa («/tmp/x.sock»): se pasa a la ruta real, como las demás.
                        r.append(formas(ruta).last ?? ruta)
                    }
                }
            }
        }
        var direccion: UInt64 = 0
        var anterior = ""
        for _ in 0..<100_000 {
            var region = proc_regionwithpathinfo()
            guard proc_pidinfo(pid, saborRegiones, direccion, &region, tam(proc_regionwithpathinfo.self)) == tam(proc_regionwithpathinfo.self) else { break }
            let ruta = texto(region.prp_vip.vip_path)
            if !ruta.isEmpty && ruta != anterior { r.append(ruta); anterior = ruta }
            let siguiente = region.prp_prinfo.pri_address &+ region.prp_prinfo.pri_size
            guard siguiente > direccion else { break }
            direccion = siguiente
        }
        return (trabajo, r)
    }
}

/// Temporales sueltos que las apps crean con mkstemp directamente en tu carpeta de temporales (/var/folders/…/T) y no
/// borran nunca: «.com.openai.codex.AbC123» es el identificador de la app, un punto y seis letras al azar.
enum TemporalesSueltos {
    /// Un temporal suelto: su ruta, lo que libera al borrarlo y su última modificación.
    struct Suelto {
        let ruta: String
        let bytes: Int64
        let modificado: Date
    }

    private static let patron = try! NSRegularExpression(pattern: #"^\.([a-z0-9-]+(\.[A-Za-z0-9-]+){2,})\.[A-Za-z0-9]{6}$"#)

    /// El identificador de la app de un temporal suelto («.com.openai.codex.AbC123» → «com.openai.codex»), o nil.
    static func app(de nombre: String) -> String? {
        guard nombre.hasPrefix("."),
              let m = patron.firstMatch(in: nombre, range: NSRange(nombre.startIndex..., in: nombre)),
              let r = Range(m.range(at: 1), in: nombre) else { return nil }
        return String(nombre[r])
    }

    /// ¿Es «<prefijo>XXXXXX», con seis letras o cifras detrás?
    static func casa(_ nombre: String, prefijo: String) -> Bool {
        guard nombre.hasPrefix(prefijo), nombre.utf8.count == prefijo.utf8.count + 6 else { return false }
        return nombre.utf8.suffix(6).allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    /// Los temporales sueltos de `prefijo` que hay directamente en `carpeta`: archivos normales tuyos (no carpetas ni
    /// enlaces). `viejos` son los que llevan `minHoras` o más sin cambios y que nadie tiene abiertos según `abiertos`;
    /// `recientes`, los demás (más nuevos o abiertos), que no se tocan.
    static func listar(en carpeta: String, prefijo: String, minHoras: Double, abiertos: ArchivosAbiertos)
        -> (viejos: [Suelto], recientes: Int, abiertosAhora: Int) {
        let limite = Date().addingTimeInterval(-minHoras * 3600)
        // La carpeta sin enlaces (/var → /private/var), como da el sistema lo que está abierto: así basta con buscar
        // cada archivo tal cual.
        let real = Rutas.real(URL(fileURLWithPath: carpeta))
        var viejos: [Suelto] = []
        var recientes = 0
        var abiertosAhora = 0
        for n in (try? FileManager.default.contentsOfDirectory(atPath: carpeta)) ?? [] where casa(n, prefijo: prefijo) {
            let ruta = carpeta + "/" + n
            var st = stat()
            guard lstat(ruta, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else { continue }
            let modificado = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            if abiertos.hayAbierto(rutaReal: real + "/" + n) != nil {
                abiertosAhora += 1
            } else if modificado > limite {
                recientes += 1
            } else {
                // Un archivo con varios nombres solo se libera al borrarlos todos: se reparte, como en el índice.
                let bytes = Int64(st.st_blocks) * 512 / Int64(max(1, st.st_nlink))
                viejos.append(Suelto(ruta: ruta, bytes: bytes, modificado: modificado))
            }
        }
        return (viejos, recientes, abiertosAhora)
    }
}

/// Lo que se mira del historial de un repositorio de git para saber si compactarlo (git gc) libera algo.
enum HistorialGit {
    /// Lo que cuenta git (`git count-objects -v`, solo lectura): «size» (objetos sueltos), «size-pack», «count»… en KiB.
    static func cuenta(_ repo: String) -> [String: Int64] {
        var datos: [String: Int64] = [:]
        for linea in Shell.ejecutar("/usr/bin/git", ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-C", repo, "count-objects", "-v"], limite: 10).salida.split(separator: "\n") {
            let partes = linea.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if partes.count == 2, let v = Int64(partes[1]) { datos[partes[0]] = v }
        }
        return datos
    }

    /// Los archivos a medio escribir que git deja en objects/pack mientras empaqueta (tmp_pack_…, tmp_idx_…, .tmp-…).
    static func temporales(en carpeta: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: carpeta)) ?? []).filter { $0.hasPrefix("tmp_") || $0.hasPrefix(".tmp-") }
    }

    /// Borra los archivos a medio escribir de objects/pack que no estaban en `previos` (los que dejó un git gc que falló),
    /// si nadie los tiene abiertos. Devuelve cuántos borró.
    @discardableResult
    static func borrarTemporales(en carpeta: String, salvo previos: Set<String>) -> Int {
        let abiertos = ArchivosAbiertos.ahora()
        guard abiertos.leidos else { return 0 }
        var borrados = 0
        for t in temporales(en: carpeta) where !previos.contains(t) {
            let ruta = carpeta + "/" + t
            if abiertos.hayAbierto(dentroDe: ruta) == nil && unlink(ruta) == 0 { borrados += 1 }
        }
        return borrados
    }

    /// Cómo está guardado el historial (.git/objects).
    struct Objetos {
        /// Lo que ocupa objects/ entero y lo que ocupa solo él: sin lo que comparte con clones de APFS o enlaces duros
        /// (una copia hecha con el Finder o un «git clone» local).
        var asignado: Int64 = 0
        var privado: Int64 = 0
        /// Objetos sueltos (lo que git empaqueta al compactar): los que comprimen bien (código, texto…) y los que ya
        /// vienen comprimidos (fotos, vídeos, zip, instaladores…), y de cada uno, los de archivos con varias versiones.
        var texto: Int64 = 0
        var textoConVersiones: Int64 = 0
        var binario: Int64 = 0
        var binarioConVersiones: Int64 = 0
        /// Lo que se pierde por guardar cada objeto suelto en bloques de 4 KiB: lo que se gana seguro al empaquetar.
        var desperdicio: Int64 = 0

        /// Lo que se espera liberar. Al empaquetar, git vuelve a comprimir cada objeto como ya lo estaba; lo que gana de
        /// verdad es guardar las versiones parecidas de un mismo archivo como diferencias. Así que cuenta la mitad del
        /// texto con varias versiones, una quinta parte del resto del texto (versiones que ya no están en ninguna rama),
        /// una décima parte de lo ya comprimido con varias versiones (las diferencias entre dos fotos o dos instaladores
        /// ahorran poco) y nada de lo ya comprimido con una sola versión (con fotos, el historial hasta crece un poco).
        var estimado: Int64 {
            desperdicio + textoConVersiones / 2 + (texto - textoConVersiones) / 5 + binarioConVersiones / 10
        }
    }

    /// Recorre .git/objects de un repositorio (solo lectura). nil si no se puede leer.
    static func analizar(repo: String) -> Objetos? {
        let raiz = repo + "/.git/objects"
        guard let rutaC = strdup(raiz) else { return nil }
        defer { free(rutaC) }
        var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
        guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return nil }
        defer { fts_close(fts) }
        var o = Objetos()
        var sueltos: [(id: String, bytes: Int64, texto: Bool)] = []
        while let e = fts_read(fts) {
            guard Int32(e.pointee.fts_info) == FTS_F else { continue }
            let st = e.pointee.fts_statp.pointee
            let ocupa = Int64(st.st_blocks) * 512
            let ruta = String(cString: e.pointee.fts_path)
            o.asignado += ocupa
            if st.st_nlink == 1 {
                o.privado += st.st_flags & UInt32(UF_COMPRESSED) != 0 ? ocupa : min(ocupa, Privado.consultar(ruta)?.privado ?? ocupa)
            }
            // Un objeto suelto: objects/ab/cdef… (40 letras en total, o 64 con SHA-256).
            let carpeta = Rutas.nombre(Rutas.padre(ruta))
            let nombre = Rutas.nombre(ruta)
            guard e.pointee.fts_level == 2, carpeta.count == 2, nombre.count == 38 || nombre.count == 62,
                  carpeta.allSatisfy(\.isHexDigit), nombre.allSatisfy(\.isHexDigit) else { continue }
            o.desperdicio += max(0, ocupa - Int64(st.st_size))
            // Comprime bien si lo guardado es bastante menos que el contenido (lo dice la cabecera del objeto).
            let texto = tamanoSinComprimir(ruta).map { Double(st.st_size) < 0.9 * Double($0) } ?? false
            sueltos.append((carpeta + nombre, Int64(st.st_size), texto))
        }
        // Si git no contesta, se cuenta como si todo tuviera varias versiones.
        let conVersiones = objetosConVersiones(repo)
        for s in sueltos {
            let varias = conVersiones?.contains(s.id) ?? true
            if s.texto {
                o.texto += s.bytes
                if varias { o.textoConVersiones += s.bytes }
            } else {
                o.binario += s.bytes
                if varias { o.binarioConVersiones += s.bytes }
            }
        }
        return o
    }

    /// El tamaño del contenido de un objeto suelto, leído de su cabecera («blob 12345\0»), que va comprimida con zlib.
    static func tamanoSinComprimir(_ ruta: String) -> Int64? {
        let fd = open(ruta, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var origen = [UInt8](repeating: 0, count: 512)
        let leidos = read(fd, &origen, origen.count)
        guard leidos > 2 else { return nil }
        var destino = [UInt8](repeating: 0, count: 64)
        // Los dos primeros bytes son la cabecera de zlib; lo demás, DEFLATE (lo que la biblioteca llama «ZLIB»).
        let n = origen.withUnsafeBufferPointer { o in
            compression_decode_buffer(&destino, destino.count, o.baseAddress! + 2, leidos - 2, nil, COMPRESSION_ZLIB)
        }
        let cabecera = String(decoding: destino.prefix(n).prefix { $0 != 0 }, as: UTF8.self)
        return cabecera.split(separator: " ").last.flatMap { Int64($0) }
    }

    /// Los objetos de los archivos (y carpetas) del historial que tienen más de una versión, según «git rev-list --objects
    /// --all» (solo lectura): solo ellos ganan de verdad al empaquetar. nil si git no contestó.
    static func objetosConVersiones(_ repo: String) -> Set<String>? {
        let r = Shell.ejecutar("/usr/bin/git", ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-C", repo, "rev-list", "--objects", "--all"], limite: 30, prioridad: .utility)
        guard r.estado == 0 else { return nil }
        var porRuta: [Substring: [Substring]] = [:]
        for linea in r.salida.split(separator: "\n") {
            guard let espacio = linea.firstIndex(of: " ") else { continue }
            porRuta[linea[linea.index(after: espacio)...], default: []].append(linea[..<espacio])
        }
        var varias = Set<String>()
        for (_, ids) in porRuta where ids.count > 1 { ids.forEach { varias.insert(String($0)) } }
        return varias
    }
}

enum Huella {
    /// Evita leer archivos desalojados en iCloud (SF_DATALESS), que forzarían una descarga involuntaria.
    private static func esLocal(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && (st.st_flags & UInt32(SF_DATALESS)) == 0
    }

    /// Conserva la identidad entre la inspección de la ruta, la apertura y el último bloque.
    /// Un archivo que cambia, se trunca o se sustituye no acredita una copia.
    static func sha256(_ url: URL) -> String? {
        var inicial = stat()
        guard lstat(url.path, &inicial) == 0, inicial.st_mode & S_IFMT == S_IFREG,
              inicial.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        func coincide(_ s: stat) -> Bool {
            s.st_dev == inicial.st_dev && s.st_ino == inicial.st_ino && s.st_size == inicial.st_size
                && s.st_mtimespec.tv_sec == inicial.st_mtimespec.tv_sec && s.st_mtimespec.tv_nsec == inicial.st_mtimespec.tv_nsec
                && s.st_ctimespec.tv_sec == inicial.st_ctimespec.tv_sec && s.st_ctimespec.tv_nsec == inicial.st_ctimespec.tv_nsec
                && s.st_mode & S_IFMT == S_IFREG && s.st_flags & UInt32(SF_DATALESS) == 0
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? h.close() }
        var estado = stat()
        guard fstat(fd, &estado) == 0, coincide(estado) else { return nil }
        var hasher = SHA256()
        var leidos: Int64 = 0
        do {
            while leidos < inicial.st_size {
                let n = Int(min(4 * 1024 * 1024, inicial.st_size - leidos))
                guard let bloque = try h.read(upToCount: n), !bloque.isEmpty else { return nil }
                hasher.update(data: bloque)
                leidos += Int64(bloque.count)
            }
        } catch {
            return nil
        }
        guard fstat(fd, &estado) == 0, coincide(estado),
              lstat(url.path, &estado) == 0, coincide(estado) else { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Huella rápida: los primeros y los últimos 64 KB (cubre el archivo entero hasta 128 KB). Descarta archivos distintos sin leerlos enteros.
    static func parcial(_ url: URL, tamano: Int64) -> String? {
        guard esLocal(url), let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        do {
            if tamano == 0 {
                return hasher.finalize().map { String(format: "%02x", $0) }.joined()
            }
            guard let inicio = try h.read(upToCount: 65_536), !inicio.isEmpty else { return nil }
            hasher.update(data: inicio)
            if tamano > 65_536 {
                let desde = UInt64(max(Int64(65_536), tamano - 65_536))
                try h.seek(toOffset: desde)
                guard let fin = try h.read(upToCount: 65_536), !fin.isEmpty else { return nil }
                hasher.update(data: fin)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
