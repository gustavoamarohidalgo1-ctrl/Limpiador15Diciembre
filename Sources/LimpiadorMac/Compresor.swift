import Compression
import Foundation

/// Qué comprimir con la compresión transparente de APFS: lo que lleva la acción `.comprimir`. Al limpiar se vuelve a
/// buscar qué archivos cumplen las reglas (`Compresor.buscar`): no se reutiliza la lista del análisis.
struct Compresion: Hashable, Sendable {
    /// Carpetas en las que se busca (rutas completas, dentro de tu carpeta personal).
    var raices: [String]
    /// Solo archivos sin cambios desde hace al menos estos días.
    var minDias: Double
    /// Si no está vacío, solo archivos con estas extensiones (en minúsculas y sin punto).
    var extensiones: Set<String> = []
    /// Las raíces son apps instaladas (.app de /Applications o ~/Applications): se entra en sus apps de dentro
    /// (ayudantes, extensiones) y la carpeta temporal va fuera de la app (`Compresor.temporalesDeApps`), para no dejar
    /// nunca nada suelto dentro de su paquete firmado. Ver `Seguridad.appPropia`.
    var apps = false
    /// Ignorar `st_ctimespec` al filtrar por antigüedad (`minDias`) y mirar solo `st_mtimespec`. Es indispensable en apps
    /// instaladas y artefactos de solo lectura porque Gatekeeper/XProtect/LaunchServices actualizan xattrs (`provenance`,
    /// `macl`) y suben `ctime` sin cambiar ni un byte del contenido.
    var ignorarCtime = false
    /// Permitir también `.jar`, `.zip`, `.war`, `.aar` en esta raíz (muestreo LZFSE decide si realmente ahorran).
    var mirarPaquetes = false
    /// Permitir entrar en paquetes `.app` anidados dentro de raíces normales (como `LibreOfficeDev.app` en
    /// `~/.cache/codex-runtimes` o `Codex Computer Use.app`), sin exigir que la raíz esté en `/Applications`.
    var permitirAppsInternas: Bool = false
    /// Solo para bibliotecas verificadas de entornos de pruebas privados. No
    /// otorga permisos de borrado, clonación o compresión general de /tmp.
    var sesionTemporal: String? = nil
    var programaMaximo: ProgramaMaximo? = nil
    /// Los paquetes de Bun requieren tratar como una unidad todos los clones aprobados.
    var bun: OptimizacionBun.Plan? = nil

    func autoriza(_ url: URL) -> Bool {
        guard let sesionTemporal else { return Seguridad.sePuedeModificar(url, apps: apps) }
        guard !apps, !ignorarCtime, !permitirAppsInternas, minDias >= 2.0/24,
              !extensiones.isEmpty, raices.contains(url.path),
              let tipo = BibliotecaDePrueba.reconocer(url.path, sesion: sesionTemporal)
        else { return false }
        return extensiones.isSubset(of: tipo.extensiones)
    }
}

/// Lo que el análisis espera ahorrar comprimiendo (o uniendo copias idénticas), archivo por archivo. Sirve para no sumar
/// dos veces lo que otro elemento seleccionado borra: comprimir o unir algo que se va a borrar no ahorra nada. Se compara
/// por identidad, porque guarda miles de archivos y la interfaz compara elementos a menudo.
final class PrevisionCompresion: Hashable, Sendable {
    struct Archivo: Sendable {
        let ruta: String
        let ahorro: Int64
        /// Solo la compresión necesita contrastar el archivo escaneado antes de cambiarlo.
        /// La clonación y la descarga de iCloud tienen sus propias comprobaciones.
        let estado: Compresor.EstadoArchivo?

        init(ruta: String, ahorro: Int64, estado: Compresor.EstadoArchivo? = nil) {
            self.ruta = ruta
            self.ahorro = ahorro
            self.estado = estado
        }
    }

    let archivos: [Archivo]
    /// Lo que ocupan ahora esos archivos.
    let ocupan: Int64
    /// Lo que se espera ahorrar.
    let ahorro: Int64
    /// Al unir copias: el archivo cuyo contenido comparten todas. Si otro elemento lo borra, no se une nada.
    let requiere: String?
    /// Los archivos y todas las carpetas que los contienen: así se sabe al momento si una ruta que otro elemento borra
    /// toca alguno, sin recorrer miles de archivos cada vez que se marca o desmarca algo (la interfaz lo pregunta a menudo).
    private let tocadas: Set<String>

    init(_ archivos: [Archivo], ocupan: Int64, requiere: String? = nil) {
        self.archivos = archivos
        self.ocupan = ocupan
        self.requiere = requiere
        ahorro = archivos.reduce(0) { $0 + $1.ahorro }
        var tocadas = Set<String>()
        for a in archivos {
            var actual = a.ruta
            // Las carpetas de un mismo sitio se repiten: se para en la primera que ya está.
            while actual.count > 1, tocadas.insert(actual).inserted { actual = Rutas.padre(actual) }
        }
        self.tocadas = tocadas
    }

    static func == (a: PrevisionCompresion, b: PrevisionCompresion) -> Bool { a === b }
    func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }

    /// La segunda búsqueda puede eliminar candidatos, nunca añadir un archivo que apareció después.
    /// También se excluyen los árboles que se iban a retirar, incluso si la retirada acabó fallando.
    func autorizados(omitirArboles: Set<String>) -> [String: Compresor.EstadoArchivo] {
        let excluir = omitirArboles.intersection(tocadas)
        var aprobados = [String: Compresor.EstadoArchivo]()
        for archivo in archivos {
            guard let estado = archivo.estado, archivo.ahorro > 0,
                  excluir.isEmpty || (!excluir.contains(archivo.ruta) && !Totales.dentroDe(archivo.ruta, excluir))
            else { continue }
            aprobados[archivo.ruta] = estado
        }
        return aprobados
    }

    /// Lo que se ahorra sin contar los archivos que están en `borradas` (rutas que otro elemento elimina) o dentro.
    func ahorro(sin borradas: Set<String>) -> Int64 {
        guard !borradas.isEmpty else { return ahorro }
        if let requiere, borradas.contains(requiere) || Totales.dentroDe(requiere, borradas) { return 0 }
        // Con pocos archivos (unir copias), se mira cada uno; con muchos (comprimir miles), se miran las borradas: solo
        // cuentan las que son uno de estos archivos o una carpeta que contiene alguno (casi nunca hay ninguna).
        guard archivos.count * 8 > borradas.count else {
            return archivos.reduce(0) { $0 + (borradas.contains($1.ruta) || Totales.dentroDe($1.ruta, borradas) ? 0 : $1.ahorro) }
        }
        let quitan = borradas.filter(tocadas.contains)
        guard !quitan.isEmpty else { return ahorro }
        return archivos.reduce(0) { suma, a in
            suma + (quitan.contains { a.ruta == $0 || a.ruta.hasPrefix($0 + "/") } ? 0 : a.ahorro)
        }
    }
}

/// Compresión transparente de APFS: el archivo ocupa menos en el disco y se lee igual (el sistema lo descomprime al
/// leerlo, como hace con sus propias apps). Si un programa vuelve a escribir en él, macOS lo descomprime solo. No se
/// borra nada: cada archivo se copia comprimido nativamente con `LZFSE` (APFS DECMPFS Tipo 12, sin tope de 512 MiB y
/// capaz de comprimir texto/Base64 y binarios grandes), se comprueba byte a byte a través del kernel y solo entonces se
/// cambia por el original con `renamex_np(RENAME_SWAP)`. Ante cualquier fallo, el original se queda como estaba.
enum Compresor {
    /// Mínimo > 1 bloque APFS (4 KiB): un archivo ≥ 4 097 B que ocupa ≥ 2 bloques (8 KiB) y comprime en 1 bloque
    /// de Resource Fork (4 KiB) ahorra al menos 4 KiB reales sin escribir xattrs inline en el catálogo APFS.
    static let tamanoMinimo: Int64 = 4_097
    /// Con DECMPFS Tipo 12 nativo (tabla de offsets UInt32 en Resource Fork) no existe el tope de 512 MiB de `ditto`:
    /// soporta archivos de hasta 4 GiB sin cargar el archivo en memoria (siempre que la salida comprimida quepa en < 3.9 GiB).
    static let tamanoMaximo: Int64 = 4 * 1024 * 1024 * 1024
    /// Espacio libre de verdad que tiene que quedar, además de lo que ocupa la copia mientras se comprueba.
    static let margenLibre: Int64 = 2_000_000_000
    /// Con LZFSE nativo se descartan los archivos que ahorran menos de un 10 % (dejan más de un 90 % de su tamaño).
    static let maximoEstimado = 0.90
    /// Un trozo de 64 KiB que con LZFSE no ahorra casi nada se guarda sin comprimir (prefijo 0xFF).
    static let trozoSinComprimir = 0.96
    /// Archivos y bytes por lote: cada lote comprime en paralelo acotado y hace dos lecturas de lo que está abierto.
    static let archivosPorLote = 150
    static let bytesPorLote: Int64 = 1 << 30

    /// Solo en modo diagnóstico con una casa de prueba, LIMPIADOR_SIN_CTIME=1 no exige la antigüedad del cambio de
    /// estado (ctime): en los archivos de prueba la fecha de modificación se finge con touch, pero ctime no se puede.
    static let mirarCtime = !(Rutas.casaDePrueba && ProcessInfo.processInfo.environment["LIMPIADOR_SIN_CTIME"] == "1")

    /// Lo que no se comprime nunca. Bases de datos y sus diarios (se escriben a trozos y suelen seguir abiertas), discos
    /// virtuales, candados, procesos y sockets, y lo que ya viene comprimido (no ganaría nada).
    static let extensionesExcluidas: Set<String> = [
        "sqlite", "sqlite3", "sqlitedb", "db", "db3", "duckdb", "realm", "ldb", "sst", "mdb", "wal", "shm",
        "qcow2", "qcow", "vmdk", "vdi", "vhd", "vhdx", "hdd", "raw", "dmg", "sparseimage", "sparsebundle", "iso", "cdr",
        "lock", "pid", "sock",
        "jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "avif", "mp3", "m4a", "aac", "flac", "ogg", "opus",
        "mp4", "m4v", "mov", "mkv", "webm", "avi",
        "zip", "gz", "tgz", "bz2", "tbz", "xz", "txz", "zst", "zstd", "lz4", "lzma", "7z", "rar", "br",
        "jar", "war", "aar", "apk", "apks", "aab", "ipa", "xip", "whl", "pkg", "woff", "woff2", "pack", "idx",
        "keystore", "jks",
    ]
    /// En las apps, estos sí se miran: muchas guardan sus .jar sin comprimir por dentro para arrancar antes (los de
    /// Android Studio e IntelliJ). La muestra decide: los que de verdad vienen comprimidos no ahorran y se quedan.
    private static let paquetesQueSeMiranEnApps: Set<String> = ["jar", "zip", "war", "aar"]
    /// Terminaciones de diarios de bases de datos y candados («historial.db-wal», «x.sqlite-journal», «.lock»).
    private static let finalesExcluidos = ["-wal", "-shm", "-journal", ".lock"]
    /// Cabecera mágica de 16 bytes de cualquier base de datos SQLite 3 (también las que no tienen extensión).
    private static let firmaSQLite: [UInt8] = Array("SQLite format 3\0".utf8)

    /// Carpetas en las que no se entra: el historial de git (ya va comprimido), las apps (macOS pide un permiso aparte
    /// para modificarlas; solo al comprimir una app, con `apps`, o una raíz con `permitirAppsInternas`, se entra en
    /// ellas), los emuladores de Android (sus discos se escriben por bloques), las bibliotecas de fotos y las carpetas
    /// temporales de esta misma compresión.
    private static func saltarCarpeta(_ nombre: String, apps: Bool, permitirAppsInternas: Bool = false) -> Bool {
        nombre == ".git" || (!apps && !permitirAppsInternas && nombre.hasSuffix(".app")) || nombre.hasSuffix(".avd") || nombre.hasSuffix(".photoslibrary")
            || nombre.hasPrefix(prefijoTemporal)
    }

    /// Archivos de firma, recibo y manifiesto de un paquete `.app` (o de sus bundles internos) que nunca se deben
    /// tocar al comprimir o clonar una app.
    static func esArchivoCriticoDeApp(_ ruta: String, raizApp: String? = nil) -> Bool {
        let relativa: String
        if let raizApp {
            let limpia = raizApp.count > 1 && raizApp.hasSuffix("/") ? String(raizApp.dropLast()) : raizApp
            relativa = ruta.hasPrefix(limpia + "/") ? String(ruta.dropFirst(limpia.count + 1)) : ruta
        } else {
            relativa = ruta
        }
        if relativa.hasPrefix("Contents/_CodeSignature/") || relativa.hasPrefix("Contents/_MASReceipt/")
            || relativa == "Contents/Info.plist" || relativa == "Contents/PkgInfo" {
            return true
        }
        if relativa.contains("/_CodeSignature/") || relativa.contains("/_MASReceipt/") {
            return true
        }
        let nombre = Rutas.nombre(relativa)
        if (nombre == "Info.plist" || nombre == "PkgInfo") && (raizApp != nil || ruta.contains(".app/")) {
            return true
        }
        return false
    }

    /// Detecta bases de datos SQLite sin extensión (como `History`, `Favicons` o `Cookies` de Chromium/Brave) leyendo
    /// sus primeros 16 bytes sin seguir enlaces ni contaminar la caché de página.
    private static func pareceSQLite(_ ruta: String) -> Bool {
        let fd = open(ruta, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var cabecera = [UInt8](repeating: 0, count: 16)
        var leidos = 0
        while leidos < 16 {
            let n = cabecera.withUnsafeMutableBytes { read(fd, $0.baseAddress! + leidos, 16 - leidos) }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            leidos += n
        }
        return cabecera == firmaSQLite
    }

    /// Devuelve la ruta del clon de firma `X/<bundleID>.code_sign_clone` asociado a `app`, si existe y es propiedad
    /// del usuario actual.
    static func clonDeFirmaDeApp(_ app: String) -> String? {
        let limpia = app.count > 1 && app.hasSuffix("/") ? String(app.dropLast()) : app
        guard let info = NSDictionary(contentsOfFile: limpia + "/Contents/Info.plist"),
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty,
              let clon = Rutas.clonDeFirma(paraBundleID: id),
              Rutas.esClonDeFirma(clon) else { return nil }
        var st = stat()
        guard lstat(clon, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else { return nil }
        return clon
    }

    /// Las raíces de paquete (carpetas con `Contents/`) dentro del clon de firma de `app`: soporta tanto el formato
    /// directo (`X/<id>.code_sign_clone/Contents`) como el de Chromium/Brave
    /// (`X/<id>.code_sign_clone/code_sign_clone.XXXXXX/<App>.app.bundle/Contents`).
    private static func raicesEnClonDeFirma(de app: String) -> [String] {
        guard let clon = clonDeFirmaDeApp(app) else { return [] }
        let fm = FileManager.default
        let uid = getuid()
        func esDirPropio(_ ruta: String) -> Bool {
            var st = stat()
            return lstat(ruta, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == uid
        }
        var raices: [String] = []
        if esDirPropio(clon + "/Contents") {
            raices.append(clon)
        }
        for h1 in (try? fm.contentsOfDirectory(atPath: clon)) ?? [] {
            let p1 = clon + "/" + h1
            guard esDirPropio(p1) else { continue }
            if esDirPropio(p1 + "/Contents") {
                raices.append(p1)
            } else {
                for h2 in (try? fm.contentsOfDirectory(atPath: p1)) ?? [] {
                    let p2 = p1 + "/" + h2
                    if esDirPropio(p2) && esDirPropio(p2 + "/Contents") {
                        raices.append(p2)
                    }
                }
            }
        }
        if raices.isEmpty { raices.append(clon) }
        return raices
    }

    /// Si una app cerrada dejó su clon transitorio `X/<bundleID>.code_sign_clone` (como Brave/Chromium),
    /// lo elimina de forma segura (validando `esClonDeFirma`, propietario, `abiertos` y `Seguridad.sePuedeBorrar`)
    /// para que sus archivos vuelvan a tener `privado == ocupa` antes de comprimir o clonar.
    @discardableResult
    static func limpiarClonDeFirmaSiCerrada(app: String, abiertos: ArchivosAbiertos) -> Bool {
        guard let clon = clonDeFirmaDeApp(app),
              abiertos.hayAbierto(dentroDe: clon) == nil,
              abiertos.hayAbierto(dentroDe: app) == nil,
              Seguridad.sePuedeBorrar(URL(fileURLWithPath: clon)) else { return false }
        do {
            try FileManager.default.removeItem(atPath: clon)
            return true
        } catch {
            return false
        }
    }

    /// Dónde van las carpetas temporales al comprimir apps: fuera de la app y en el mismo disco (tu carpeta personal y
    /// /Applications están en el volumen de datos), para que una compresión cortada nunca deje nada suelto dentro de un
    /// paquete firmado.
    static var temporalesDeApps: String { Rutas.enHome("Library/Application Support/LimpiadorMac/comprimiendo").path }

    /// Las banderas con las que un archivo no se toca: ya comprimido, inmutable, solo para añadir, del sistema, sin
    /// datos en el disco (dataless: leerlo lo descargaría de la nube) o seguido por su número de documento.
    private static let banderasProhibidas = UInt32(UF_COMPRESSED) | UInt32(UF_IMMUTABLE) | UInt32(UF_APPEND)
        | UInt32(UF_TRACKED) | UInt32(SF_IMMUTABLE) | UInt32(SF_APPEND) | UInt32(SF_RESTRICTED) | UInt32(SF_NOUNLINK)
        | UInt32(SF_DATALESS)

    /// Lee el tipo de compresión APFS DECMPFS de `ruta` (`com.apple.decmpfs`): p. ej. `8` = LZVN en Resource Fork,
    /// `12` = LZFSE en Resource Fork, `7`/`11` = inline. Devuelve `nil` si no existe o su cabecera está mal formada.
    static func tipoDecmpfs(_ ruta: String) -> UInt32? {
        let opciones = XATTR_NOFOLLOW | XATTR_SHOWCOMPRESSION
        var buf = [UInt8](repeating: 0, count: 64)
        var leidos = getxattr(ruta, "com.apple.decmpfs", &buf, buf.count, 0, opciones)
        if leidos < 0 && errno == ERANGE {
            let tam = getxattr(ruta, "com.apple.decmpfs", nil, 0, 0, opciones)
            guard tam >= 16, tam <= 65_536 else { return nil }
            buf = [UInt8](repeating: 0, count: tam)
            leidos = getxattr(ruta, "com.apple.decmpfs", &buf, buf.count, 0, opciones)
        }
        guard leidos >= 16 else { return nil }
        let magic = UInt32(buf[0]) | (UInt32(buf[1]) << 8) | (UInt32(buf[2]) << 16) | (UInt32(buf[3]) << 24)
        guard magic == 0x636d7066 else { return nil }
        return UInt32(buf[4]) | (UInt32(buf[5]) << 8) | (UInt32(buf[6]) << 16) | (UInt32(buf[7]) << 24)
    }

    // MARK: Estado de un archivo

    struct Tiempo: Hashable, Sendable {
        let s: Int
        let ns: Int
        init(_ t: timespec) { s = t.tv_sec; ns = t.tv_nsec }
        var ts: timespec { timespec(tv_sec: s, tv_nsec: ns) }
    }

    /// Lo que se sabe de un archivo (lstat): sirve para comprobar que no cambió entre un paso y el siguiente.
    struct EstadoArchivo: Equatable, Sendable {
        let dispositivo: Int32
        let inodo: UInt64
        let tamano: Int64
        /// Lo que ocupa en el disco (bloques asignados).
        let ocupa: Int64
        let enlaces: UInt16
        let modo: UInt16
        let banderas: UInt32
        let dueno: uid_t
        let grupo: gid_t
        let modificado: Tiempo
        let cambiado: Tiempo
        let creado: Tiempo
        let accedido: Tiempo

        init(_ st: stat) {
            dispositivo = st.st_dev
            inodo = st.st_ino
            tamano = Int64(st.st_size)
            ocupa = Int64(st.st_blocks) * 512
            enlaces = st.st_nlink
            modo = st.st_mode
            banderas = st.st_flags
            dueno = st.st_uid
            grupo = st.st_gid
            modificado = Tiempo(st.st_mtimespec)
            cambiado = Tiempo(st.st_ctimespec)
            creado = Tiempo(st.st_birthtimespec)
            accedido = Tiempo(st.st_atimespec)
        }

        init?(ruta: String) {
            var st = stat()
            guard lstat(ruta, &st) == 0 else { return nil }
            self.init(st)
        }

        var esRegular: Bool { modo & S_IFMT == S_IFREG }

        /// Es el mismo archivo y nadie lo cambió: ni su contenido ni sus atributos (ctime cambia con cualquier cosa).
        func sinCambios(desde o: EstadoArchivo) -> Bool {
            dispositivo == o.dispositivo && inodo == o.inodo && tamano == o.tamano && modificado == o.modificado
                && cambiado == o.cambiado && banderas == o.banderas && modo == o.modo && enlaces == o.enlaces
        }

        /// Es el mismo archivo y su contenido no cambió (tras moverlo de carpeta su ctime cambia, así que no se mira).
        func mismoContenido(que o: EstadoArchivo) -> Bool {
            dispositivo == o.dispositivo && inodo == o.inodo && tamano == o.tamano && modificado == o.modificado
        }
    }

    // MARK: Buscar

    /// Un archivo que se puede comprimir.
    struct Candidato: Sendable {
        /// Tal como se escribió la raíz (como las demás rutas de la app).
        let ruta: String
        /// La misma ruta sin enlaces en sus carpetas: así la da el sistema para lo que está abierto.
        let rutaReal: String
        /// Índice de su raíz en `Compresion.raices`.
        let raiz: Int
        let estado: EstadoArchivo
        /// Lo que se espera ahorrar.
        var ahorro: Int64 = 0
        /// Solo para las imágenes de distribución de un SDK temporal. El tamaño de
        /// bloques puede superar ligeramente al privado por los metadatos de APFS.
        var privadoSDK: Int64? = nil
        var recuperable: Int64 { privadoSDK ?? estado.ocupa }
    }

    /// Lo que encontró una búsqueda: los candidatos y lo que se quedó fuera, para explicarlo.
    struct Busqueda: Sendable {
        var candidatos: [Candidato] = []
        var cambiaronDesdeAnalisis = 0
        /// Cambiados hace menos de `minDias`.
        var recientes = 0
        /// Abiertos por algún programa (o cargados en memoria, si son programas o librerías).
        var abiertos = 0
        /// Clones de APFS o con varios nombres (enlaces duros): comprimirlos ocuparía más, no menos.
        var compartidos = 0
        /// De más de 512 MiB: ditto no los comprime.
        var grandes = 0
        var bytesGrandes: Int64 = 0
        /// Se estima que ahorran menos de un 20 % (ditto no los comprimiría).
        var noRentan = 0
        /// Ya estaban comprimidos.
        var yaComprimidos = 0
        var bytesYaComprimidos: Int64 = 0
        /// Lo que ocupan todos los archivos que se miraron (también los que no son tuyos o no se pueden comprimir): con
        /// las apps sirve para saber cuánto supone el ahorro.
        var bytesVistos: Int64 = 0
        /// Lo que miden (su tamaño, no lo que ocupan) todos los que se miraron y, de eso, los que ya venían comprimidos: con
        /// las apps dice qué parte ya viene comprimida (WhatsApp, Xcode…).
        var tamanoVisto: Int64 = 0
        var tamanoYaComprimido: Int64 = 0
        /// Los mayores de 512 MiB que se quedan como están (nombre y lo que ocupan), para decirlo.
        var nombresGrandes: [(nombre: String, bytes: Int64)] = []
        /// Al buscar en apps: macOS no deja modificar alguna de sus carpetas (EPERM: falta el permiso «Gestión de apps»).
        /// Sus archivos cuentan igual como candidatos; al comprimir, el primer intercambio lo confirma y se para.
        var faltaPermiso = false
        /// El archivo más reciente de los candidatos.
        var masReciente: Date?

        var ocupan: Int64 { candidatos.reduce(0) { $0 + $1.estado.ocupa } }
        var ahorro: Int64 { candidatos.reduce(0) { $0 + $1.ahorro } }
    }

    /// Los archivos de `c` que se pueden comprimir: regulares, tuyos, con un solo nombre, sin banderas especiales, de 16 KiB
    /// a 512 MiB, sin cambios desde hace `minDias` (fecha de modificación y de cambio de estado), que no comparten bloques
    /// con un clon, que nadie tiene abiertos según `abiertos` y que no están excluidos por su tipo. Con `estimar`, además
    /// solo los que se estima que ditto comprimirá (ver `estimar`). Los de `excluir` no se tocan (las copias que se van a
    /// unir con otra: comprimidas ahora, dejarían de estarlo al cambiarlas por un clon). `ahora` solo se cambia en las
    /// pruebas.
    static func buscar(_ c: Compresion, abiertos: ArchivosAbiertos, estimar: Bool = true, excluir: Set<String> = [],
                       ahora: Date = Date(), ignorarAbiertos: Bool = false, paraRoot: Bool = false,
                       autorizados: [String: EstadoArchivo]? = nil) -> Busqueda {
        var b = Busqueda()
        let limite = Int(ahora.timeIntervalSince1970 - c.minDias * 86400)
        let uid: uid_t = paraRoot ? 0 : getuid()
        let comprobarCtime = mirarCtime && !c.ignorarCtime && !c.apps
        // Para cambiar un archivo por su copia hay que poder escribir en su carpeta (algunas herramientas dejan las
        // suyas de solo lectura): se mira una vez por carpeta.
        var carpetaAnterior = ""
        var sePuedeEscribir = false
        // En APFS los archivos comprimidos recién clonados pueden informar `copias == 0` pero comparten `clon`:
        // si dos candidatos Tipo 8 comparten el mismo `clon`, se descartan aquí para no duplicar bloques.
        var clonesTipo8: [UInt64: [Int]] = [:]
        for (i, raizOriginal) in c.raices.enumerated() {
            let raiz = raizOriginal.count > 1 && raizOriginal.hasSuffix("/") ? String(raizOriginal.dropLast()) : raizOriginal
            guard paraRoot || c.autoriza(URL(fileURLWithPath: raiz)) else { continue }
            let imagenSDK = c.sesionTemporal != nil && c.extensiones == ["img"]
            let real = Rutas.real(URL(fileURLWithPath: raiz))
            let raicesClonDeFirma = (ignorarAbiertos && c.apps) ? Self.raicesEnClonDeFirma(de: raiz) : []
            guard let rutaC = strdup(raiz) else { continue }
            defer { free(rutaC) }
            var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
            guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { continue }
            defer { fts_close(fts) }
            while let e = fts_read(fts) {
                let tipo = Int32(e.pointee.fts_info)
                // El nombre está al final de la ruta (sin cambiar de carpeta, fts da la ruta entera).
                func leerNombre() -> String {
                    String(cString: e.pointee.fts_path + (Int(e.pointee.fts_pathlen) - Int(e.pointee.fts_namelen)))
                }
                if tipo == FTS_D {
                    if c.sesionTemporal != nil {
                        let s = e.pointee.fts_statp.pointee
                        let nombre = leerNombre()
                        if s.st_uid != getuid() || s.st_mode & 0o022 != 0 || Seguridad.nombreProtegido(nombre)
                            || nombre.hasPrefix(".") || nombre.hasSuffix(".framework") {
                            fts_set(fts, e, FTS_SKIP)
                            continue
                        }
                    }
                    if e.pointee.fts_level > 0 && saltarCarpeta(leerNombre(), apps: c.apps, permitirAppsInternas: c.permitirAppsInternas) {
                        fts_set(fts, e, FTS_SKIP)
                    }
                    continue
                }
                guard tipo == FTS_F else { continue }
                let st = e.pointee.fts_statp.pointee
                let ocupa = Int64(st.st_blocks) * 512
                b.bytesVistos += ocupa
                b.tamanoVisto += Int64(st.st_size)
                let yaComprimido = (st.st_flags & UInt32(UF_COMPRESSED)) != 0
                let esTipo8Actualizable: Bool
                var rutaLeida: String? = nil
                if yaComprimido {
                    if st.st_uid == uid, st.st_size >= tamanoMinimo, ocupa >= 8_192, st.st_mode & S_IRUSR != 0 {
                        let p = String(cString: e.pointee.fts_path)
                        if Self.tipoDecmpfs(p) == 8 {
                            esTipo8Actualizable = true
                            rutaLeida = p
                        } else {
                            b.tamanoYaComprimido += Int64(st.st_size)
                            b.yaComprimidos += 1
                            b.bytesYaComprimidos += ocupa
                            continue
                        }
                    } else {
                        b.tamanoYaComprimido += Int64(st.st_size)
                        if st.st_uid == uid, st.st_size >= tamanoMinimo, st.st_mode & S_IRUSR != 0 {
                            b.yaComprimidos += 1
                            b.bytesYaComprimidos += ocupa
                        }
                        continue
                    }
                } else {
                    guard st.st_uid == uid, st.st_size >= tamanoMinimo, ocupa >= 8_192, st.st_mode & S_IRUSR != 0 else { continue }
                    esTipo8Actualizable = false
                }
                func contarTipo8ComoYaComprimido() {
                    if esTipo8Actualizable {
                        b.tamanoYaComprimido += Int64(st.st_size)
                        b.yaComprimidos += 1
                        b.bytesYaComprimidos += ocupa
                    }
                }
                let prohibidas = esTipo8Actualizable ? (banderasProhibidas & ~UInt32(UF_COMPRESSED)) : banderasProhibidas
                guard st.st_flags & prohibidas == 0 else {
                    contarTipo8ComoYaComprimido()
                    continue
                }
                let nombre = leerNombre()
                if c.sesionTemporal != nil && (st.st_mode & 0o022 != 0 || nombre.hasPrefix(".")
                    || Seguridad.nombreProtegido(nombre)) { continue }
                guard !nombre.hasPrefix("._"), !finalesExcluidos.contains(where: { nombre.hasSuffix($0) }) else {
                    contarTipo8ComoYaComprimido()
                    continue
                }
                let ext = (nombre as NSString).pathExtension.lowercased()
                guard !extensionesExcluidas.contains(ext) || ((c.apps || c.mirarPaquetes) && paquetesQueSeMiranEnApps.contains(ext)),
                      c.extensiones.isEmpty || c.extensiones.contains(ext) else {
                    contarTipo8ComoYaComprimido()
                    continue
                }
                let ruta = rutaLeida ?? String(cString: e.pointee.fts_path)
                if ext == "bin", c.extensiones == Escaner.tiposObjetoCargo190,
                   !Escaner.cacheIncrementalRust(ruta, en: raiz) { continue }
                if let programa = c.programaMaximo, !programa.admite(ruta, en: raiz, estado: st) { continue }
                if imagenSDK && !BibliotecaDePrueba.baseDelSDK(ruta, en: raiz, st) { continue }
                if let autorizados {
                    guard let previo = autorizados[ruta] else { continue }
                    guard EstadoArchivo(st).sinCambios(desde: previo) else {
                        b.cambiaronDesdeAnalisis += 1
                        continue
                    }
                }
                if (c.apps || c.permitirAppsInternas) && esArchivoCriticoDeApp(ruta, raizApp: c.apps ? raiz : nil) {
                    contarTipo8ComoYaComprimido()
                    continue
                }
                if st.st_size > tamanoMaximo {
                    if esTipo8Actualizable { b.tamanoYaComprimido += Int64(st.st_size) }
                    b.grandes += 1
                    b.bytesGrandes += ocupa
                    b.nombresGrandes.append((nombre, ocupa))
                    continue
                }
                guard st.st_mtimespec.tv_sec <= limite, !comprobarCtime || st.st_ctimespec.tv_sec <= limite else {
                    if esTipo8Actualizable { b.tamanoYaComprimido += Int64(st.st_size) }
                    b.recientes += 1
                    continue
                }
                guard !excluir.contains(ruta) else {
                    contarTipo8ComoYaComprimido()
                    continue
                }
                let carpeta = Rutas.padre(ruta)
                if !paraRoot {
                    if carpeta != carpetaAnterior {
                        carpetaAnterior = carpeta
                        sePuedeEscribir = access(carpeta, W_OK) == 0
                        // Dentro de una app, EPERM con permisos de escritura es el permiso «Gestión de apps» de macOS: se
                        // cuenta (para decirlo y pedirlo), no es una carpeta de solo lectura.
                        if !sePuedeEscribir && c.apps && c.programaMaximo == nil && errno == EPERM {
                            sePuedeEscribir = true
                            b.faltaPermiso = true
                        }
                    }
                    guard sePuedeEscribir else {
                        contarTipo8ComoYaComprimido()
                        continue
                    }
                }
                if ext.isEmpty && pareceSQLite(ruta) {
                    contarTipo8ComoYaComprimido()
                    continue
                }
                let sufijo = ruta.hasPrefix(raiz) ? String(ruta.dropFirst(raiz.count)) : ""
                let rutaReal = sufijo.isEmpty ? real : (sufijo.hasPrefix("/") ? real + sufijo : real + "/" + sufijo)
                if !ignorarAbiertos && abiertos.hayAbierto(rutaReal: rutaReal) != nil {
                    if esTipo8Actualizable { b.tamanoYaComprimido += Int64(st.st_size) }
                    b.abiertos += 1
                    continue
                }
                // Un clon comparte sus bloques con otra copia: la copia comprimida ocuparía espacio nuevo y el clon
                // seguiría reteniendo el de siempre. Si el sistema no sabe decirlo, tampoco se toca.
                // Al analizar apps abiertas (`ignorarAbiertos && c.apps`), si la única copia adicional es el clon
                // transitorio `X/<bundleID>.code_sign_clone` (que se borra al cerrar la app), sí se cuenta como candidato.
                // En archivos Tipo 8 (`UF_COMPRESSED`), APFS devuelve siempre `privado == 0`: la compartición se comprueba
                // mediante `copias >= 2` (y descartando abajo cualquier `clon` repetido con `copias == 0`).
                guard st.st_nlink == 1, let privado = Privado.consultar(ruta) else {
                    if esTipo8Actualizable { b.tamanoYaComprimido += Int64(st.st_size) }
                    b.compartidos += 1
                    continue
                }
                let esCompartido = esTipo8Actualizable ? (privado.copias >= 2) : (privado.privado < ocupa)
                if imagenSDK {
                    // Toda la longitud lógica debe ser privada. No convertir discos
                    // dispersos ni clones. El resto de los bloques no se acredita.
                    guard privado.copias <= 1, privado.privado >= Int64(st.st_size) else {
                        b.compartidos += 1
                        continue
                    }
                } else if esCompartido {
                    guard ignorarAbiertos && c.apps && !raicesClonDeFirma.isEmpty && sufijo.hasPrefix("/")
                            && privado.clon != 0 && privado.copias >= 2 else {
                        if esTipo8Actualizable { b.tamanoYaComprimido += Int64(st.st_size) }
                        b.compartidos += 1
                        continue
                    }
                    let copiasEnClon = raicesClonDeFirma.reduce(0) { n, base in
                        Privado.consultar(base + sufijo)?.clon == privado.clon ? n + 1 : n
                    }
                    guard copiasEnClon > 0 && privado.copias == UInt32(1 + copiasEnClon) else {
                        if esTipo8Actualizable { b.tamanoYaComprimido += Int64(st.st_size) }
                        b.compartidos += 1
                        continue
                    }
                }
                if esTipo8Actualizable && privado.copias == 0 && privado.clon != 0 {
                    clonesTipo8[privado.clon, default: []].append(b.candidatos.count)
                }
                b.candidatos.append(Candidato(ruta: ruta, rutaReal: rutaReal, raiz: i, estado: EstadoArchivo(st),
                                              privadoSDK: imagenSDK ? min(ocupa, privado.privado) : nil))
            }
        }
        let indicesTipo8Duplicados = Set(clonesTipo8.values.filter { $0.count >= 2 }.joined())
        if !indicesTipo8Duplicados.isEmpty {
            b.compartidos += indicesTipo8Duplicados.count
            for idx in indicesTipo8Duplicados {
                b.tamanoYaComprimido += b.candidatos[idx].estado.tamano
            }
            b.candidatos = b.candidatos.enumerated().compactMap { indicesTipo8Duplicados.contains($0.offset) ? nil : $0.element }
        }
        if estimar {
            // Leer muestras de miles de archivos: en paralelo.
            final class Caja: @unchecked Sendable { var ahorros: [Int: Int64] = [:] }
            let caja = Caja()
            let candado = NSLock()
            let lista = b.candidatos
            DispatchQueue.concurrentPerform(iterations: lista.count) { j in
                let ahorro = Self.estimar(lista[j].ruta, tamano: lista[j].estado.tamano, ocupa: lista[j].recuperable)
                candado.lock()
                caja.ahorros[j] = ahorro
                candado.unlock()
            }
            for j in b.candidatos.indices { b.candidatos[j].ahorro = caja.ahorros[j] ?? 0 }
            for cand in b.candidatos where cand.ahorro == 0 {
                if (cand.estado.banderas & UInt32(UF_COMPRESSED)) != 0 {
                    b.yaComprimidos += 1
                    b.bytesYaComprimidos += cand.estado.ocupa
                    b.tamanoYaComprimido += cand.estado.tamano
                } else {
                    b.noRentan += 1
                }
            }
            b.candidatos.removeAll { $0.ahorro == 0 }
        }
        b.masReciente = b.candidatos.map { Date(timeIntervalSince1970: TimeInterval($0.estado.modificado.s)) }.max()
        return b
    }

    /// Lo que se espera ahorrar al comprimir un archivo con `LZFSE` (DECMPFS Tipo 12), o 0 si no compensa.
    /// Para archivos pequeños (≤ 64 KiB, 1 trozo) mide el archivo completo sin error de muestreo (`tableBytes = 8`).
    /// Para archivos ya comprimidos en DECMPFS Tipo 8 (LZVN), compara los bloques LZFSE estimados contra `ocupa` (bloques
    /// LZVN actuales) y exige ahorrar al menos 1 bloque real de 4 KiB (y ≥ 4 % al muestrear). Para archivos sin comprimir
    /// grandes, muestrea bloques de 64 KiB repartidos por todo el archivo y exige ahorro ≥ 10 %.
    static func estimar(_ ruta: String, tamano: Int64, ocupa: Int64) -> Int64 {
        guard tamano >= tamanoMinimo, ocupa >= 8_192 else { return 0 }
        let trozo = 65_536
        let fd = open(ruta, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var st = stat()
        let yaComprimido = fstat(fd, &st) == 0 && (st.st_flags & UInt32(UF_COMPRESSED)) != 0
        _ = fcntl(fd, F_NOCACHE, 1)
        let trozos = Int((tamano + Int64(trozo) - 1) / Int64(trozo))
        if trozos == 1 {
            let n = Int(tamano)
            var buf = [UInt8](repeating: 0, count: n)
            var leidos = 0
            while leidos < n {
                let r = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + leidos, n - leidos, off_t(leidos)) }
                if r < 0 { if errno == EINTR { continue }; return 0 }
                if r == 0 { break }
                leidos += r
            }
            guard leidos == n else { return 0 }
            var destino = [UInt8](repeating: 0, count: n + 4096)
            let cLen = compression_encode_buffer(&destino, destino.count, buf, n, nil, COMPRESSION_LZFSE)
            guard cLen > 0, cLen < n else { return 0 }
            let exactBytes = Int64(cLen) + 8
            let blocks = ((exactBytes + 4095) / 4096) * 4096
            guard blocks < ocupa else { return 0 }
            return ocupa - blocks
        }
        let muestras = trozos >= 128 ? min(64, max(16, trozos / 8)) : min(trozos, max(4, trozos / 16))
        let elegidos = muestras == trozos ? Array(0..<trozos) : (0..<muestras).map { (2 * $0 + 1) * trozos / (2 * muestras) }
        var buf = [UInt8](repeating: 0, count: trozo)
        var destino = [UInt8](repeating: 0, count: trozo + 4096)
        var leidos = 0
        var estimado = 0.0
        for i in elegidos {
            let n = pread(fd, &buf, trozo, off_t(i) * off_t(trozo))
            guard n > 0 else { break }
            let c = compression_encode_buffer(&destino, destino.count, buf, n, nil, COMPRESSION_LZFSE)
            leidos += n
            estimado += (c > 0 && Double(c) <= trozoSinComprimir * Double(n)) ? Double(c) : Double(n + 1)
        }
        guard leidos > 0 else { return 0 }
        let proporcion = estimado / Double(leidos)
        let tableBytes = Int64(trozos + 1) * 4
        if yaComprimido {
            let estimatedCompressed = Int64((Double(tamano) * proporcion).rounded(.up))
            guard estimatedCompressed + tableBytes < 3_900_000_000 else { return 0 }
            let ocupara = ((estimatedCompressed + tableBytes + 4095) / 4096) * 4096
            let ahorro = ocupa - ocupara
            let minimoAhorro = muestras == trozos ? Int64(4_096) : max(Int64(4_096), Int64((Double(ocupa) * 0.04).rounded(.up)))
            return ahorro >= minimoAhorro ? ahorro : 0
        }
        guard proporcion <= maximoEstimado else { return 0 }
        // DECMPFS Tipo 12: tabla de (trozos + 1) offsets UInt32 en Resource Fork; bloques de 4 KiB.
        let estimatedCompressed = Int64((Double(tamano) * proporcion).rounded(.up))
        guard estimatedCompressed + tableBytes < 3_900_000_000 else { return 0 }
        let ocupara = ((estimatedCompressed + tableBytes + 4095) / 4096) * 4096
        let ahorro = ocupa - ocupara
        return ahorro >= 4_096 ? ahorro : 0
    }

    // MARK: Comprimir

    /// Pasos en los que una prueba puede intervenir (abrir el archivo, cambiarlo…) o simular un fallo.
    enum Paso: Sendable { case copiado, verificado, antesDeCambiar, cambiado, antesDeBorrar }
    /// `.fallar` hace que ese paso falle (y se deshaga lo hecho con ese archivo); `.abortar` para en seco sin recoger
    /// nada, como si la app se cerrara de golpe.
    enum Simulado: Sendable { case seguir, fallar, abortar }
    typealias Simulacion = (Paso, String) -> Simulado

    struct Resultado: Sendable {
        /// Archivos comprimidos y lo que se ahorró de verdad (bloques antes menos bloques después).
        var comprimidos = 0
        var ahorro: Int64 = 0
        /// Lo mismo por raíz, para el historial.
        var porRaiz: [String: (archivos: Int, ahorro: Int64)] = [:]
        /// ditto no los comprimió (no ganaba bastante): se quedan como estaban.
        var noSeDejaron = 0
        /// Abiertos por algún programa al ir a cambiarlos.
        var abiertos = 0
        /// Cambiaron entre la búsqueda y el momento de cambiarlos (alguien escribió en ellos).
        var cambiaron = 0
        /// Lo que falló (el original se queda como estaba).
        var fallos: [String] = []
        /// Se paró porque no quedaba espacio libre con margen.
        var sinEspacio = false
        /// Se paró porque se pidió detener.
        var detenido = false
        /// Se paró porque algo empezó a usar lo que se comprimía (el emulador, por ejemplo).
        var enUsoPor: String?
        /// Copias de una compresión que se cortó y que no se pudieron dar por repetidas: se dejan donde están.
        var copiasGuardadas: [String] = []
        /// macOS no dejó cambiar un archivo de una app (EPERM o EACCES al intercambiarlo): falta el permiso «Gestión de
        /// apps». Se para ahí y lo que no se cambió se queda como estaba.
        var sinPermiso = false
        /// Los archivos que se cambiaron de verdad (solo al comprimir apps o al descomprimir): para poder deshacerlo.
        var archivos: [String] = []
        /// Al descomprimir: lo que vuelven a ocupar de más (bloques después menos bloques antes).
        var aumento: Int64 = 0
    }

    /// Qué hace un lote: comprimir (`ditto --hfsCompression`) o deshacerlo (`ditto --nopreserveHFSCompression`, que
    /// escribe el contenido sin comprimir). El resto del camino (copia, comprobación byte a byte, intercambio atómico y
    /// vuelta atrás si algo cambia) es el mismo.
    enum Sentido: Sendable { case comprimir, descomprimir }

    /// Nombre de las carpetas temporales: «.limpiador-<UUID>», dentro de la raíz que se comprime.
    static let prefijoTemporal = ".limpiador-"

    /// Comprime los archivos de `c`, de lote en lote. Por cada archivo:
    /// 1. ditto --noclone --hfsCompression deja una copia comprimida en una carpeta temporal de la misma raíz;
    /// 2. se comprueba la copia: comprimida, del mismo tamaño, con el mismo contenido byte a byte y los mismos permisos,
    ///    dueño, banderas, atributos extendidos y ACL; se le ponen las fechas del original (creación, modificación y
    ///    acceso), que ditto no conserva todas;
    /// 3. si el original no cambió y nadie lo tiene abierto, se intercambian los dos de golpe (renamex_np con
    ///    RENAME_SWAP): la copia comprimida queda en su sitio y el original, en la carpeta temporal. Mientras el
    ///    intercambio se pueda deshacer, la copia no se deja escribir (lo que alguien escribiera en ella se perdería al
    ///    devolver el original);
    /// 4. se vuelve a mirar: si un programa tenía abierto el original (ahora lo tendría en la carpeta temporal) o lo
    ///    cambió durante el intercambio, se deshace; si no, se borra el original y la copia recupera sus permisos.
    /// Ante cualquier fallo, el original se queda como estaba y se borra la copia. `enUso` se mira antes de cada lote
    /// (para lo que no se debe tocar mientras algo funciona, como el emulador). Los archivos de `excluir` se saltan (ver
    /// `buscar`). `libre` y `simular` solo se cambian en las pruebas.
    static func comprimir(_ c: Compresion, progreso: (_ hechos: Int, _ total: Int, _ ahorro: Int64) -> Void = { _, _, _ in },
                          cancelado: () -> Bool = { false }, enUso: () -> String? = { nil }, excluir: Set<String> = [],
                          omitirArboles: Set<String> = [], prevision: PrevisionCompresion? = nil,
                          libre: () -> Int64 = { InfoDisco.libreAhora() }, simular: Simulacion? = nil) -> Resultado {
        var r = Resultado()
        if let plan = c.bun {
            let omitidas = omitirArboles.union(excluir)
            guard c == plan.compresion, prevision === plan.prevision,
                  !OptimizacionBun.conflicto(plan, borradas: omitidas) else {
                r.cambiaron = 1
                return r
            }
            return OptimizacionBun.ejecutar(plan, progreso: progreso, cancelado: cancelado,
                                            enUso: enUso, omitirArboles: omitidas)
        }
        let autorizados = prevision?.autorizados(omitirArboles: omitirArboles)
        if (c.sesionTemporal != nil || c.programaMaximo != nil) && prevision == nil { return r }
        if autorizados?.isEmpty == true { return r }
        let raices = c.raices.filter {
            !omitirArboles.contains($0) && !Totales.dentroDe($0, omitirArboles)
                && c.autoriza(URL(fileURLWithPath: $0))
        }
        guard !raices.isEmpty else { return r }
        var seleccion = c
        seleccion.raices = raices
        guard let temporal = prepararTemporal(apps: c.apps, &r) else { return r }
        for raiz in raices { r.copiasGuardadas += recogerRestos(en: raiz) }
        let abiertos = ArchivosAbiertos.ahora()
        guard abiertos.leidos else {
            r.fallos.append("No pude ver qué archivos tienen abiertos los programas, así que no comprimí nada.")
            return r
        }
        // Con una selección explícita, los clones de firma tienen su propio elemento de limpieza.
        // Una casilla de compresión nunca autoriza por sí sola a eliminar esa carpeta.
        if c.apps && prevision == nil && enUso() == nil {
            for raiz in raices {
                _ = limpiarClonDeFirmaSiCerrada(app: raiz, abiertos: abiertos)
            }
        }
        let busqueda = buscar(seleccion, abiertos: abiertos, excluir: excluir, autorizados: autorizados)
        r.abiertos = busqueda.abiertos
        r.cambiaron = busqueda.cambiaronDesdeAnalisis
        let lotes = agrupar(busqueda.candidatos, raices: raices, temporal: temporal, primeroSolo: c.apps)
        // Las carpetas temporales van en la raíz de cada lote: se apunta dónde, para recoger sus restos aunque la app se
        // cierre de golpe y ahí ya no quede nada que comprimir (las de las apps van siempre a `temporalesDeApps`).
        let usadas = c.apps ? [] : Array(Set(lotes.map(\.raiz))).sorted()
        apuntarRaices(usadas)
        procesarLotes(lotes, total: busqueda.candidatos.count, sentido: .comprimir, anotar: c.apps, &r, progreso: progreso,
                      cancelado: cancelado, enUso: enUso, libre: libre, simular: simular)
        olvidarRaices(usadas.filter { !tieneRestos($0) })
        return r
    }

    /// Deshace la compresión de esos archivos (los que comprimió esta app, apuntados en `AppsComprimidas`): cada uno se
    /// copia sin comprimir con `ditto --nopreserveHFSCompression`, se comprueba byte a byte y se cambia por el comprimido
    /// con el mismo intercambio atómico. Solo se tocan los que siguen comprimidos, son tuyos, no tienen otros nombres y
    /// nadie tiene abiertos; si algo falla, el archivo se queda comprimido (se lee igual). Con `apps`, la carpeta
    /// temporal va fuera de la app. `raiz` es la carpeta (la app) dentro de la que tienen que estar todos.
    static func descomprimir(_ rutas: [String], raiz: String, apps: Bool,
                             progreso: (_ hechos: Int, _ total: Int, _ aumento: Int64) -> Void = { _, _, _ in },
                             cancelado: () -> Bool = { false }, enUso: () -> String? = { nil },
                             libre: () -> Int64 = { InfoDisco.libreAhora() }, simular: Simulacion? = nil) -> Resultado {
        var r = Resultado()
        guard Seguridad.sePuedeModificar(URL(fileURLWithPath: raiz), apps: apps) else {
            r.fallos.append("\(Formato.rutaCorta(raiz)): no es una carpeta que pueda modificar.")
            return r
        }
        guard let temporal = prepararTemporal(apps: apps, &r) else { return r }
        r.copiasGuardadas += recogerRestos(en: raiz)
        let abiertos = ArchivosAbiertos.ahora()
        guard abiertos.leidos else {
            r.fallos.append("No pude ver qué archivos tienen abiertos los programas, así que no descomprimí nada.")
            return r
        }
        let raizLimpia = raiz.count > 1 && raiz.hasSuffix("/") ? String(raiz.dropLast()) : raiz
        let real = Rutas.real(URL(fileURLWithPath: raizLimpia))
        var candidatos: [Candidato] = []
        for ruta in Set(rutas).sorted() where ruta.hasPrefix(raizLimpia + "/") {
            guard let e = EstadoArchivo(ruta: ruta), e.esRegular, e.dueno == getuid(), e.enlaces == 1,
                  e.modo & S_IRUSR != 0,
                  e.banderas & UInt32(UF_COMPRESSED) != 0, e.banderas & (banderasProhibidas & ~UInt32(UF_COMPRESSED)) == 0,
                  access(Rutas.padre(ruta), W_OK) == 0 || (apps && errno == EPERM) else { continue }
            let sufijo = String(ruta.dropFirst(raizLimpia.count))
            let rutaReal = sufijo.hasPrefix("/") ? real + sufijo : real + "/" + sufijo
            guard abiertos.hayAbierto(rutaReal: rutaReal) == nil else {
                r.abiertos += 1
                continue
            }
            candidatos.append(Candidato(ruta: ruta, rutaReal: rutaReal, raiz: 0, estado: e))
        }
        let lotes = agrupar(candidatos, raices: [raizLimpia], temporal: temporal, primeroSolo: apps)
        let usadas = apps || lotes.isEmpty ? [] : [raizLimpia]
        apuntarRaices(usadas)
        procesarLotes(lotes, total: candidatos.count, sentido: .descomprimir, anotar: true, &r, progreso: progreso,
                      cancelado: cancelado, enUso: enUso, libre: libre, simular: simular)
        olvidarRaices(usadas.filter { !tieneRestos($0) })
        return r
    }

    /// Comprime en LZFSE Tipo 12 una app de root en `/Applications` ya validada (invocado únicamente desde
    /// `OptimizadorAppsRoot` ejecutándose con `geteuid() == 0` y firma comprobada antes y después).
    static func comprimirComoRoot(raiz: String, temporalBase: String, excluir: Set<String> = [],
                                  cancelado: () -> Bool = { false }, enUso: () -> String? = { nil }) -> Resultado {
        var r = Resultado()
        guard geteuid() == 0 else {
            r.fallos.append("Se necesitan privilegios de administrador para comprimir apps de root.")
            return r
        }
        let abiertos = ArchivosAbiertos.ahora()
        guard abiertos.leidos else {
            r.fallos.append("No pude ver qué archivos estaban abiertos.")
            return r
        }
        let c = Compresion(raices: [raiz], minDias: 1, apps: true, ignorarCtime: true)
        let busqueda = buscar(c, abiertos: abiertos, excluir: excluir, paraRoot: true)
        r.abiertos = busqueda.abiertos
        let lotes = agrupar(busqueda.candidatos, raices: [raiz], temporal: temporalBase, primeroSolo: false)
        procesarLotes(lotes, total: busqueda.candidatos.count, sentido: .comprimir, anotar: true, &r,
                      progreso: { _, _, _ in }, cancelado: cancelado, enUso: enUso, libre: { InfoDisco.libreAhora() },
                      simular: nil)
        return r
    }

    /// Reversión automática como root si la firma de una app fallara tras comprimirla.
    static func descomprimirComoRoot(_ rutas: [String], raiz: String, temporalBase: String) -> Resultado {
        var r = Resultado()
        guard geteuid() == 0 else { return r }
        let abiertos = ArchivosAbiertos.ahora()
        guard abiertos.leidos else { return r }
        let raizLimpia = raiz.count > 1 && raiz.hasSuffix("/") ? String(raiz.dropLast()) : raiz
        let real = Rutas.real(URL(fileURLWithPath: raizLimpia))
        var candidatos: [Candidato] = []
        for ruta in Set(rutas).sorted() where ruta.hasPrefix(raizLimpia + "/") {
            guard let e = EstadoArchivo(ruta: ruta), e.esRegular, e.enlaces == 1,
                  e.banderas & UInt32(UF_COMPRESSED) != 0,
                  e.banderas & (banderasProhibidas & ~UInt32(UF_COMPRESSED)) == 0 else { continue }
            let sufijo = String(ruta.dropFirst(raizLimpia.count))
            let rutaReal = sufijo.hasPrefix("/") ? real + sufijo : real + "/" + sufijo
            guard abiertos.hayAbierto(rutaReal: rutaReal) == nil else { continue }
            candidatos.append(Candidato(ruta: ruta, rutaReal: rutaReal, raiz: 0, estado: e))
        }
        let lotes = agrupar(candidatos, raices: [raizLimpia], temporal: temporalBase, primeroSolo: false)
        procesarLotes(lotes, total: candidatos.count, sentido: .descomprimir, anotar: true, &r,
                      progreso: { _, _, _ in }, cancelado: { false }, enUso: { nil },
                      libre: { InfoDisco.libreAhora() }, simular: nil)
        return r
    }

    /// Comprime de forma atómica un grupo completo de clones APFS hermanos (que comparten el mismo `cloneID` y sin clones
    /// externos fuera de `rutas`): comprime una copia temporal en LZFSE Tipo 12, clona (`clonefile`) ese archivo
    /// comprimido para cada hermano igualando sus metadatos y realiza `renamex_np(RENAME_SWAP)` de todo el grupo.
    /// Si cualquier paso o comprobación de archivos abiertos falla, revierte TODOS los intercambios realizados.
    static func comprimirGrupoDeClones(
        rutas: [String],
        apps: Bool,
        paraRoot: Bool = false,
        cancelado: () -> Bool = { false }
    ) -> (ahorro: Int64, comprimidos: Int, clonados: Int, fallos: [String]) {
        guard !cancelado() else { return (0, 0, 0, []) }
        if paraRoot && geteuid() != 0 {
            return (0, 0, 0, ["Se necesitan privilegios de administrador para comprimir clones de root."])
        }
        var vistas = Set<String>()
        let lista = rutas.filter { vistas.insert($0).inserted }
        guard lista.count >= 2 else { return (0, 0, 0, []) }

        let uid: uid_t = paraRoot ? 0 : getuid()
        var entradas: [(ruta: String, rutaReal: String, estado: EstadoArchivo)] = []
        var inodosVistos = Set<UInt64>()
        var dispositivoComun: Int32? = nil
        var tamanoComun: Int64? = nil
        var clonComun: UInt64? = nil
        var esTipo8Comun: Bool? = nil

        for ruta in lista {
            let url = URL(fileURLWithPath: ruta)
            let real = Rutas.real(url)
            if paraRoot {
                guard !real.hasPrefix("/System/"), !real.contains("/../"), !real.hasSuffix("/..") else { return (0, 0, 0, []) }
            } else {
                guard Seguridad.sePuedeModificar(url, apps: apps) else { return (0, 0, 0, []) }
            }
            if apps || ruta.contains(".app/") || real.contains(".app/") {
                guard !esArchivoCriticoDeApp(ruta), !esArchivoCriticoDeApp(real) else { return (0, 0, 0, []) }
            }
            guard let e = EstadoArchivo(ruta: ruta), e.esRegular, e.enlaces == 1,
                  e.tamano >= tamanoMinimo, e.tamano <= tamanoMaximo, e.ocupa >= 8_192,
                  e.modo & S_IRUSR != 0 else { return (0, 0, 0, []) }
            if !paraRoot { guard e.dueno == uid else { return (0, 0, 0, []) } }
            guard inodosVistos.insert(e.inodo).inserted else { return (0, 0, 0, []) }

            let esComp = (e.banderas & UInt32(UF_COMPRESSED)) != 0
            if esComp {
                guard Self.tipoDecmpfs(ruta) == 8,
                      (e.banderas & (banderasProhibidas & ~UInt32(UF_COMPRESSED))) == 0 else { return (0, 0, 0, []) }
            } else {
                guard (e.banderas & banderasProhibidas) == 0 else { return (0, 0, 0, []) }
            }

            guard let info = Privado.consultar(ruta), info.clon != 0 else { return (0, 0, 0, []) }
            // Sin clones externos fuera del grupo: para archivos sin comprimir, `copias` es siempre el refcount exacto;
            // para Tipo 8, APFS informa `copias == refcnt` (p. ej. Word↔PowerPoint) o `0` (clones recientes de rsrc).
            if esComp {
                guard info.copias == 0 || info.copias == UInt32(lista.count) else { return (0, 0, 0, []) }
            } else {
                guard info.copias == UInt32(lista.count) else { return (0, 0, 0, []) }
            }

            if let d = dispositivoComun { guard e.dispositivo == d else { return (0, 0, 0, []) } } else { dispositivoComun = e.dispositivo }
            if let t = tamanoComun { guard e.tamano == t else { return (0, 0, 0, []) } } else { tamanoComun = e.tamano }
            if let c = clonComun { guard info.clon == c else { return (0, 0, 0, []) } } else { clonComun = info.clon }
            if let t8 = esTipo8Comun { guard esComp == t8 else { return (0, 0, 0, []) } } else { esTipo8Comun = esComp }

            entradas.append((ruta: ruta, rutaReal: real, estado: e))
        }

        let estado0 = entradas[0].estado
        guard InfoDisco.libreAhora() >= estado0.tamano + margenLibre else {
            return (0, 0, 0, ["No queda espacio libre suficiente con margen para comprimir el grupo de clones."])
        }

        let abiertosIniciales = ArchivosAbiertos.ahora()
        guard abiertosIniciales.leidos else {
            return (0, 0, 0, ["No pude ver qué archivos estaban abiertos; no comprimí el grupo de clones."])
        }
        for ent in entradas {
            guard abiertosIniciales.hayAbierto(rutaReal: ent.rutaReal) == nil else { return (0, 0, 0, []) }
        }

        // Carpeta temporal en el mismo volumen APFS: nunca dentro de un paquete `.app` firmado.
        let padre0 = Rutas.padre(entradas[0].ruta)
        let usarPadre0 = !apps && !paraRoot && !padre0.contains(".app/") && !entradas[0].rutaReal.contains(".app/")
            && access(padre0, W_OK) == 0
        let baseTemp: String
        let raizRegistrada: String?
        if paraRoot {
            baseTemp = "/private/var/tmp"
            raizRegistrada = nil
        } else if usarPadre0 {
            baseTemp = padre0
            raizRegistrada = padre0
        } else {
            baseTemp = temporalesDeApps
            do {
                try FileManager.default.createDirectory(atPath: baseTemp, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch {
                return (0, 0, 0, ["No pude crear la carpeta temporal \(Formato.rutaCorta(baseTemp)): \(error.localizedDescription)."])
            }
            raizRegistrada = nil
        }

        var carpetas = FechasDeCarpetas()
        var carpetasSoloLectura: [String: UInt16] = [:]
        if usarPadre0 { carpetas.anotar(padre0) }
        defer {
            carpetas.restaurar()
            for (dir, modoOrig) in carpetasSoloLectura { _ = chmod(dir, modoOrig) }
            if let rReg = raizRegistrada, !tieneRestos(rReg) { olvidarRaices([rReg]) }
        }

        let nombreTemp = prefijoTemporal + UUID().uuidString
        let tempDir = baseTemp + "/" + nombreTemp
        if let rReg = raizRegistrada { apuntarRaices([rReg]) }
        guard mkdir(tempDir, 0o700) == 0 else {
            return (0, 0, 0, ["No pude crear la carpeta temporal en \(Formato.rutaCorta(baseTemp)) (\(String(cString: strerror(errno))))."])
        }
        let tempDirReal = Rutas.real(URL(fileURLWithPath: tempDir))
        var stTmp = stat()
        guard lstat(tempDir, &stTmp) == 0, stTmp.st_dev == estado0.dispositivo else {
            rmdir(tempDir)
            return (0, 0, 0, ["\(Formato.rutaCorta(entradas[0].ruta)): la carpeta temporal no está en el mismo volumen APFS."])
        }

        var manifiesto = ""
        for (idx, ent) in entradas.enumerated() {
            manifiesto += Self.lineaDeManifiesto("\(idx)/\(Rutas.nombre(ent.ruta))", ent.estado.modo, ent.ruta)
        }
        guard FileManager.default.createFile(atPath: tempDir + "/lote.txt", contents: Data(manifiesto.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            rmdir(tempDir)
            return (0, 0, 0, ["No pude preparar la carpeta temporal en \(Formato.rutaCorta(baseTemp))."])
        }

        func limpiarTempVacio() {
            for idx in entradas.indices { _ = rmdir(tempDir + "/\(idx)") }
            let quedan = ((try? FileManager.default.contentsOfDirectory(atPath: tempDir)) ?? []).filter { $0 != "lote.txt" }
            if quedan.isEmpty {
                unlink(tempDir + "/lote.txt")
                rmdir(tempDir)
            }
        }

        // Paso 1: comprimir `entradas[0]` a LZFSE Tipo 12, verificar byte a byte e igualar sus metadatos.
        let sub0 = tempDir + "/0"
        guard mkdir(sub0, 0o700) == 0 else {
            limpiarTempVacio()
            return (0, 0, 0, ["No pude crear subcarpeta temporal para el grupo de clones."])
        }
        let temp0 = sub0 + "/" + Rutas.nombre(entradas[0].ruta)
        let resComp = comprimirArchivoLZFSEInterno(origen: entradas[0].ruta, destino: temp0, estadoEsperado: estado0, cancelado: cancelado)
        guard resComp == .hecha else {
            unlink(temp0)
            limpiarTempVacio()
            if resComp == .fallo && !cancelado() {
                return (0, 0, 0, ["\(Formato.rutaCorta(entradas[0].ruta)): no pude crear su copia comprimida LZFSE."])
            }
            return (0, 0, 0, [])
        }
        guard let stTemp0 = EstadoArchivo(ruta: temp0), stTemp0.esRegular,
              (stTemp0.banderas & UInt32(UF_COMPRESSED)) != 0,
              Self.tipoDecmpfs(temp0) == 12,
              stTemp0.ocupa < estado0.ocupa,
              stTemp0.tamano == estado0.tamano,
              mismoContenido(entradas[0].ruta, temp0, tamano: estado0.tamano),
              let estadoTemp0 = igualarMetadatosComprimidos(de: entradas[0].ruta, estado0, en: temp0, paraRoot: paraRoot) else {
            unlink(temp0)
            limpiarTempVacio()
            return (0, 0, 0, [])
        }
        let clonNuevo = Privado.consultar(temp0)?.clon

        struct PreparadoClon {
            let ruta: String
            let rutaReal: String
            let temp: String
            let estado: EstadoArchivo
            let estadoTemp: EstadoArchivo
        }
        var preparados: [PreparadoClon] = [
            PreparadoClon(ruta: entradas[0].ruta, rutaReal: entradas[0].rutaReal, temp: temp0,
                          estado: estado0, estadoTemp: estadoTemp0)
        ]

        // Paso 2: clonar (`clonefile`) `temp0` para cada hermano `entradas[1...]`, verificar contenido e igualar metadatos.
        var fallos: [String] = []
        var paso2Ok = true
        for idx in 1..<entradas.count {
            if cancelado() {
                paso2Ok = false
                break
            }
            let ent = entradas[idx]
            let sub = tempDir + "/\(idx)"
            guard mkdir(sub, 0o700) == 0 else {
                paso2Ok = false
                break
            }
            let tempSib = sub + "/" + Rutas.nombre(ent.ruta)
            guard clonefile(temp0, tempSib, UInt32(CLONE_NOFOLLOW)) == 0 else {
                fallos.append("\(Formato.rutaCorta(ent.ruta)): no pude clonar la copia comprimida (\(String(cString: strerror(errno)))).")
                paso2Ok = false
                break
            }
            guard mismoContenido(ent.ruta, tempSib, tamano: ent.estado.tamano),
                  let estadoTempSib = igualarMetadatosComprimidos(de: ent.ruta, ent.estado, en: tempSib, paraRoot: paraRoot) else {
                unlink(tempSib)
                paso2Ok = false
                break
            }
            if let cn = clonNuevo, cn != 0, let cs = Privado.consultar(tempSib)?.clon, cs != 0, cs != cn {
                unlink(tempSib)
                paso2Ok = false
                break
            }
            preparados.append(PreparadoClon(ruta: ent.ruta, rutaReal: ent.rutaReal, temp: tempSib,
                                            estado: ent.estado, estadoTemp: estadoTempSib))
        }
        guard paso2Ok, preparados.count == entradas.count else {
            for p in preparados { unlink(p.temp) }
            limpiarTempVacio()
            return (0, 0, 0, fallos)
        }

        // Paso 3: revalidar abiertos/sin cambios y ejecutar `renamex_np(RENAME_SWAP)` atómico de todo el grupo.
        if cancelado() {
            for p in preparados { unlink(p.temp) }
            limpiarTempVacio()
            return (0, 0, 0, [])
        }
        let antesSwap = ArchivosAbiertos.ahora()
        guard antesSwap.leidos else {
            for p in preparados { unlink(p.temp) }
            limpiarTempVacio()
            return (0, 0, 0, ["No pude volver a comprobar qué archivos estaban abiertos."])
        }
        for p in preparados {
            guard antesSwap.hayAbierto(rutaReal: p.rutaReal) == nil,
                  EstadoArchivo(ruta: p.ruta)?.sinCambios(desde: p.estado) ?? false else {
                for q in preparados { unlink(q.temp) }
                limpiarTempVacio()
                return (0, 0, 0, [])
            }
        }
        for p in preparados {
            let dirPadre = Rutas.padre(p.ruta)
            carpetas.anotar(dirPadre)
            if !paraRoot && access(dirPadre, W_OK) != 0 && carpetasSoloLectura[dirPadre] == nil {
                var stD = stat()
                if lstat(dirPadre, &stD) == 0, (stD.st_mode & S_IFMT) == S_IFDIR, stD.st_uid == uid {
                    let modoOrig = stD.st_mode & 0o7777
                    if modoOrig & 0o200 == 0, chmod(dirPadre, modoOrig | 0o200) == 0 {
                        carpetasSoloLectura[dirPadre] = modoOrig
                    }
                }
            }
            guard Self.quitarEscritura(p.temp, p.estado.modo) else {
                for q in preparados { unlink(q.temp) }
                limpiarTempVacio()
                return (0, 0, 0, ["\(Formato.rutaCorta(p.ruta)): no pude preparar su copia comprimida (\(String(cString: strerror(errno))))."])
            }
        }

        var intercambiados: [PreparadoClon] = []
        var falloSwap: String? = nil
        for p in preparados {
            guard renamex_np(p.temp, p.ruta, UInt32(RENAME_SWAP)) == 0 else {
                falloSwap = "\(Formato.rutaCorta(p.ruta)): no pude cambiarlo por la copia comprimida (\(String(cString: strerror(errno))))."
                break
            }
            intercambiados.append(p)
            guard EstadoArchivo(ruta: p.temp)?.mismoContenido(que: p.estado) ?? false else {
                falloSwap = "\(Formato.rutaCorta(p.ruta)): cambió durante el intercambio."
                break
            }
        }

        func revertirTodo(_ motivo: String?) {
            if let motivo { fallos.append(motivo) }
            var devueltas: [Devuelta] = []
            let rutasIntercambiadas = Set(intercambiados.map(\.ruta))
            for p in preparados where !rutasIntercambiadas.contains(p.ruta) { unlink(p.temp) }
            for p in intercambiados.reversed() {
                if let enSuSitio = EstadoArchivo(ruta: p.ruta),
                   enSuSitio.mismoContenido(que: p.estadoTemp),
                   renamex_np(p.temp, p.ruta, UInt32(RENAME_SWAP)) == 0 {
                    devueltas.append(Devuelta(ruta: p.temp, estado: p.estadoTemp, original: p.ruta))
                } else {
                    fallos.append("\(Formato.rutaCorta(p.ruta)): cambió durante la reversión; guardé la versión anterior en \(Formato.rutaCorta(p.temp)).")
                }
            }
            if !devueltas.isEmpty {
                let fin = ArchivosAbiertos.ahora()
                for d in devueltas {
                    let real = tempDirReal + d.ruta.dropFirst(tempDir.count)
                    let ahora = EstadoArchivo(ruta: d.ruta)
                    if let ahora, !ahora.mismoContenido(que: d.estado) {
                        fallos.append(Self.escritoEnElResto(d.original, resto: d.ruta))
                    } else if fin.leidos && fin.hayAbierto(rutaReal: real) == nil && ahora != nil {
                        unlink(d.ruta)
                    }
                }
            }
            limpiarTempVacio()
        }

        if let falloSwap {
            revertirTodo(falloSwap)
            return (0, 0, 0, fallos)
        }

        // Paso 4: verificar que NINGÚN original desplazado tenga descriptores abiertos ni haya cambiado antes de borrar ninguno.
        let despuesSwap = ArchivosAbiertos.ahora()
        var todosLimpios = despuesSwap.leidos
        if todosLimpios {
            for p in intercambiados {
                let enTempReal = tempDirReal + p.temp.dropFirst(tempDir.count)
                if despuesSwap.hayAbierto(rutaReal: enTempReal) != nil {
                    todosLimpios = false
                    break
                }
                guard EstadoArchivo(ruta: p.temp)?.mismoContenido(que: p.estado) ?? false else {
                    todosLimpios = false
                    break
                }
            }
        }
        guard todosLimpios else {
            revertirTodo(nil)
            return (0, 0, 0, fallos)
        }

        for p in intercambiados {
            if unlink(p.temp) != 0 {
                fallos.append("\(Formato.rutaCorta(p.temp)): no pude borrar la copia antigua tras el intercambio.")
            }
            if !Self.ponerPermisos(p.ruta, inodo: p.estadoTemp.inodo, modo: p.estado.modo) {
                fallos.append("\(Formato.rutaCorta(p.ruta)): quedó comprimido, pero no pude devolverle sus permisos (\(String(p.estado.modo & 0o7777, radix: 8))).")
            }
        }
        limpiarTempVacio()

        let ocupaDespues = EstadoArchivo(ruta: entradas[0].ruta)?.ocupa ?? estadoTemp0.ocupa
        let ahorro = max(0, estado0.ocupa - ocupaDespues)
        return (ahorro: ahorro, comprimidos: 1, clonados: entradas.count - 1, fallos: fallos)
    }

    /// Iguala metadatos de un archivo ya comprimido (`UF_COMPRESSED`) copiando xattrs, ACL, dueño/grupo, permisos,
    /// banderas (conservando siempre `UF_COMPRESSED`) y fechas de creación/modificación/acceso.
    private static func igualarMetadatosComprimidos(de origen: String, _ o: EstadoArchivo, en destino: String,
                                                    paraRoot: Bool) -> EstadoArchivo? {
        let comprimida = UInt32(UF_COMPRESSED)
        guard chmod(destino, 0o600) == 0 else { return nil }
        guard igualarAtributos(de: origen, en: destino), igualarACL(de: origen, en: destino) else { return nil }
        guard let c = EstadoArchivo(ruta: destino) else { return nil }
        if c.grupo != o.grupo || c.dueno != o.dueno {
            if paraRoot || geteuid() == 0 {
                guard lchown(destino, o.dueno, o.grupo) == 0 else { return nil }
            } else if c.dueno == o.dueno {
                guard lchown(destino, uid_t.max, o.grupo) == 0 else { return nil }
            } else {
                return nil
            }
        }
        guard chmod(destino, o.modo & 0o7777) == 0 else { return nil }
        let banderasExtras = o.banderas & ~comprimida
        let banderasObjetivo = banderasExtras | comprimida
        if let cur = EstadoArchivo(ruta: destino), cur.banderas != banderasObjetivo {
            guard lchflags(destino, banderasObjetivo) == 0 else { return nil }
        }
        guard ponerFechas(destino, o), let f = EstadoArchivo(ruta: destino) else { return nil }
        guard (f.banderas & comprimida) != 0,
              (f.banderas & ~comprimida) == banderasExtras,
              f.modo == o.modo, f.dueno == o.dueno, f.grupo == o.grupo,
              f.tamano == o.tamano, f.modificado == o.modificado, f.creado == o.creado else { return nil }
        return f
    }

    /// La carpeta en la que se crean las temporales: nil (y no se hace nada) si es la de las apps y no se pudo crear.
    /// "" quiere decir «en la raíz de cada lote», como siempre. Con apps se recogen también los restos de una compresión
    /// de apps que se cortó.
    private static func prepararTemporal(apps: Bool, _ r: inout Resultado) -> String? {
        guard apps else { return "" }
        let carpeta = temporalesDeApps
        do {
            try FileManager.default.createDirectory(atPath: carpeta, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            r.fallos.append("No pude crear la carpeta temporal \(Formato.rutaCorta(carpeta)) (\(error.localizedDescription)); no toqué nada.")
            return nil
        }
        r.copiasGuardadas += recogerRestos(en: carpeta)
        return carpeta
    }

    /// Procesa los lotes uno a uno, mirando antes de cada uno si se pidió detener, si algo empezó a usarlo y si queda
    /// sitio con margen. Para en cuanto macOS no deja cambiar un archivo (`sinPermiso`).
    private static func procesarLotes(_ lotes: [Lote], total: Int, sentido: Sentido, anotar: Bool, _ r: inout Resultado,
                                      progreso: (_ hechos: Int, _ total: Int, _ ahorro: Int64) -> Void,
                                      cancelado: () -> Bool, enUso: () -> String?, libre: () -> Int64,
                                      simular: Simulacion?) {
        var hechos = 0
        progreso(0, total, 0)
        for lote in lotes {
            if cancelado() {
                r.detenido = true
                break
            }
            if let quien = enUso() {
                r.enUsoPor = quien
                break
            }
            // La copia ocupa espacio hasta que se borra el original: tiene que caber con margen.
            let necesario = lote.casillas.joined().reduce(Int64(0)) { $0 + $1.estado.tamano }
            guard libre() >= necesario + margenLibre else {
                r.sinEspacio = true
                break
            }
            guard procesar(lote, sentido: sentido, anotar: anotar, &r, cancelado: cancelado, enUso: enUso, simular: simular) else { return }
            hechos += lote.casillas.joined().count
            progreso(hechos, total, sentido == .comprimir ? r.ahorro : r.aumento)
            if r.sinPermiso { break }
        }
    }

    // MARK: Compresión nativa LZFSE (APFS DECMPFS Tipo 12) y descompresión streaming

    /// Resultado interno de escribir una copia comprimida/descomprimida nativa.
    private enum ResultadoCopia { case hecha, noComprime, cambio, fallo }

    /// Escribe en `destino` una copia comprimida nativamente con APFS DECMPFS Tipo 12 (`COMPRESSION_LZFSE` en bloques
    /// de 64 KiB dentro del Resource Fork `..namedfork/rsrc`, más cabecera `com.apple.decmpfs` y bandera `UF_COMPRESSED`).
    /// Opera en streaming con memoria constante (< 256 KiB), sin tope de 512 MiB y sin lanzar subprocesos.
    static func comprimirArchivoLZFSE(origen: String, destino: String, estadoEsperado: EstadoArchivo,
                                      cancelado: () -> Bool = { false }) -> Bool {
        comprimirArchivoLZFSEInterno(origen: origen, destino: destino, estadoEsperado: estadoEsperado, cancelado: cancelado) == .hecha
    }

    private static func comprimirArchivoLZFSEInterno(origen: String, destino: String, estadoEsperado: EstadoArchivo,
                                                     cancelado: () -> Bool) -> ResultadoCopia {
        let tamano = estadoEsperado.tamano
        guard tamano >= tamanoMinimo, tamano <= tamanoMaximo, estadoEsperado.ocupa >= 8_192 else { return .noComprime }
        let srcFd = open(origen, O_RDONLY | O_NOFOLLOW)
        guard srcFd >= 0 else { return .cambio }
        defer { close(srcFd) }
        var stSrc = stat()
        guard fstat(srcFd, &stSrc) == 0 else { return .cambio }
        let actual = EstadoArchivo(stSrc)
        guard actual.esRegular, actual.ocupa >= 8_192, actual.sinCambios(desde: estadoEsperado) else { return .cambio }
        _ = fcntl(srcFd, F_NOCACHE, 1)

        let chunkSz = 65_536
        let nChunks = Int((tamano + Int64(chunkSz) - 1) / Int64(chunkSz))
        let tableBytes = (nChunks + 1) * 4
        let limiteRsrc: UInt64 = UInt64(UInt32.max) - 131_072

        let dstFd = open(destino, O_CREAT | O_EXCL | O_RDWR, 0o600)
        guard dstFd >= 0 else { return .fallo }
        var exito = false
        defer {
            close(dstFd)
            if !exito { unlink(destino) }
        }

        let rsrcPath = destino + "/..namedfork/rsrc"
        let rfd = open(rsrcPath, O_CREAT | O_TRUNC | O_WRONLY, 0o600)
        guard rfd >= 0 else { return .fallo }
        var rfdCerrado = false
        defer { if !rfdCerrado { close(rfd) } }
        _ = fcntl(rfd, F_NOCACHE, 1)
        guard lseek(rfd, off_t(tableBytes), SEEK_SET) == off_t(tableBytes) else { return .fallo }

        var offsets = [UInt32](repeating: 0, count: nChunks + 1)
        var curOff = UInt64(tableBytes)
        var srcBuf = [UInt8](repeating: 0, count: chunkSz)
        var cmpBuf = [UInt8](repeating: 0, count: chunkSz + 4096)
        let rawMarker: [UInt8] = [0xFF]
        var leidosTotal: Int64 = 0

        for idx in 0..<nChunks {
            if (idx & 63) == 0 && cancelado() { return .fallo }
            let porLeer = Int(min(Int64(chunkSz), tamano - leidosTotal))
            var n = 0
            while n < porLeer {
                let r = srcBuf.withUnsafeMutableBytes { read(srcFd, $0.baseAddress! + n, porLeer - n) }
                if r < 0 { if errno == EINTR { continue }; return .fallo }
                if r == 0 { break }
                n += r
            }
            guard n == porLeer else { return .cambio }
            leidosTotal += Int64(n)

            offsets[idx] = UInt32(curOff).littleEndian
            let cLen = cmpBuf.withUnsafeMutableBytes { dstRaw in
                srcBuf.withUnsafeBytes { srcRaw in
                    compression_encode_buffer(dstRaw.bindMemory(to: UInt8.self).baseAddress!, dstRaw.count,
                                              srcRaw.bindMemory(to: UInt8.self).baseAddress!, n, nil, COMPRESSION_LZFSE)
                }
            }
            if cLen > 0 && cLen < n {
                guard curOff + UInt64(cLen) < limiteRsrc else { return .noComprime }
                guard escribirTodo(rfd, cmpBuf, count: cLen) else { return .fallo }
                curOff += UInt64(cLen)
            } else {
                guard curOff + UInt64(n + 1) < limiteRsrc else { return .noComprime }
                guard escribirTodo(rfd, rawMarker, count: 1), escribirTodo(rfd, srcBuf, count: n) else { return .fallo }
                curOff += UInt64(n + 1)
            }
        }
        guard leidosTotal == tamano else { return .cambio }
        // Si no ahorra ni siquiera un bloque real frente a lo que ocupa el original, no compensa.
        let bloquesEstimados = ((Int64(curOff) + 4095) / 4096) * 4096
        guard bloquesEstimados < estadoEsperado.ocupa else { return .noComprime }

        offsets[nChunks] = UInt32(curOff).littleEndian
        let tablaOk = offsets.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let w = pwrite(rfd, raw.baseAddress! + off, raw.count - off, off_t(off))
                if w < 0 { if errno == EINTR { continue }; return false }
                if w == 0 { return false }
                off += w
            }
            return true
        }
        guard tablaOk else { return .fallo }
        close(rfd)
        rfdCerrado = true

        // Cabecera com.apple.decmpfs (16 bytes): magic "fpmc" (0x636d7066 LE), tipo 12 (LZFSE rsrc), tamaño original UInt64 LE.
        var hdr = [UInt8](repeating: 0, count: 16)
        var magic = UInt32(0x636d7066).littleEndian
        var ctype = UInt32(12).littleEndian
        var usz = UInt64(tamano).littleEndian
        memcpy(&hdr[0], &magic, 4)
        memcpy(&hdr[4], &ctype, 4)
        memcpy(&hdr[8], &usz, 8)
        guard fsetxattr(dstFd, "com.apple.decmpfs", hdr, hdr.count, 0, 0) == 0 else { return .fallo }
        guard fchflags(dstFd, UInt32(UF_COMPRESSED)) == 0 else { return .fallo }

        var stDst = stat()
        guard fstat(dstFd, &stDst) == 0,
              (stDst.st_flags & UInt32(UF_COMPRESSED)) != 0,
              Int64(stDst.st_blocks) * 512 < estadoEsperado.ocupa else { return .noComprime }
        exito = true
        return .hecha
    }

    /// Copia descomprimida nativa en streaming (el kernel APFS descomprime `origen` al leerlo; se escribe sin `UF_COMPRESSED`).
    private static func descomprimirArchivoNativo(origen: String, destino: String, estadoEsperado: EstadoArchivo,
                                                  cancelado: () -> Bool) -> ResultadoCopia {
        let srcFd = open(origen, O_RDONLY | O_NOFOLLOW)
        guard srcFd >= 0 else { return .cambio }
        defer { close(srcFd) }
        var stSrc = stat()
        guard fstat(srcFd, &stSrc) == 0 else { return .cambio }
        let actual = EstadoArchivo(stSrc)
        guard actual.esRegular, actual.sinCambios(desde: estadoEsperado) else { return .cambio }
        _ = fcntl(srcFd, F_NOCACHE, 1)

        let dstFd = open(destino, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard dstFd >= 0 else { return .fallo }
        var exito = false
        defer {
            close(dstFd)
            if !exito { unlink(destino) }
        }
        _ = fcntl(dstFd, F_NOCACHE, 1)

        var buf = [UInt8](repeating: 0, count: 1 << 20)
        var total: Int64 = 0
        while true {
            if cancelado() { return .fallo }
            let r = buf.withUnsafeMutableBytes { read(srcFd, $0.baseAddress!, $0.count) }
            if r < 0 { if errno == EINTR { continue }; return .fallo }
            if r == 0 { break }
            guard escribirTodo(dstFd, buf, count: r) else { return .fallo }
            total += Int64(r)
        }
        guard total == estadoEsperado.tamano else { return .cambio }
        exito = true
        return .hecha
    }

    private static func escribirTodo(_ fd: Int32, _ buf: [UInt8], count: Int) -> Bool {
        var hecho = 0
        while hecho < count {
            let w = buf.withUnsafeBytes { write(fd, $0.baseAddress! + hecho, count - hecho) }
            if w < 0 { if errno == EINTR { continue }; return false }
            if w == 0 { return false }
            hecho += w
        }
        return true
    }

    /// Unos cuantos archivos de una misma raíz que se comprimen juntos. Cada casilla es una carpeta temporal (y una
    /// llamada a ditto) en la que no se repite ningún nombre. `temporal` es donde se crea la carpeta temporal del lote
    /// (la raíz, o la de las apps).
    struct Lote {
        let raiz: String
        let raizReal: String
        let temporal: String
        let temporalReal: String
        var casillas: [[Candidato]] = []

        init(raiz: String, raizReal: String, temporal: String, casillas: [[Candidato]] = []) {
            self.raiz = raiz
            self.raizReal = raizReal
            self.temporal = temporal.isEmpty ? raiz : temporal
            temporalReal = temporal.isEmpty ? raizReal : Rutas.real(URL(fileURLWithPath: temporal))
            self.casillas = casillas
        }
    }

    /// Con `primeroSolo` (apps), el primer lote de cada raíz lleva un solo archivo, el más pequeño: si macOS no deja
    /// modificar la app (falta «Gestión de apps»), se sabe sin haber comprimido un lote entero.
    private static func agrupar(_ candidatos: [Candidato], raices: [String], temporal: String, primeroSolo: Bool = false) -> [Lote] {
        var lotes: [Lote] = []
        let porRaiz = Dictionary(grouping: candidatos, by: \.raiz)
        for i in porRaiz.keys.sorted() {
            let raiz = raices[i]
            let raizReal = Rutas.real(URL(fileURLWithPath: raiz))
            var lote = Lote(raiz: raiz, raizReal: raizReal, temporal: temporal)
            var nombres: [Set<String>] = []
            var archivos = 0
            var bytes: Int64 = 0
            var lista = porRaiz[i, default: []].sorted(by: { $0.ruta < $1.ruta })
            if primeroSolo, let k = lista.indices.min(by: { lista[$0].estado.tamano < lista[$1].estado.tamano }) {
                lotes.append(Lote(raiz: raiz, raizReal: raizReal, temporal: temporal, casillas: [[lista.remove(at: k)]]))
            }
            for cand in lista {
                if archivos > 0 && (archivos >= archivosPorLote || bytes + cand.estado.tamano > bytesPorLote) {
                    lotes.append(lote)
                    lote = Lote(raiz: raiz, raizReal: raizReal, temporal: temporal)
                    nombres = []
                    archivos = 0
                    bytes = 0
                }
                // El disco (APFS) no distingue mayúsculas ni las formas de escribir una tilde: «Foo.txt» y «foo.txt» serían
                // el mismo archivo en la carpeta temporal y ditto dejaría uno solo para los dos. Se comparan así.
                let nombre = Self.claveDeNombre(Rutas.nombre(cand.ruta))
                if let k = nombres.firstIndex(where: { !$0.contains(nombre) }) {
                    nombres[k].insert(nombre)
                    lote.casillas[k].append(cand)
                } else {
                    nombres.append([nombre])
                    lote.casillas.append([cand])
                }
                archivos += 1
                bytes += cand.estado.tamano
            }
            if archivos > 0 { lotes.append(lote) }
        }
        return lotes
    }

    /// Un nombre como lo compara el disco: sin distinguir mayúsculas ni las formas de escribir una letra con tilde (si
    /// junta dos nombres que el disco distingue, solo cuesta una casilla más; al revés, se pisarían dos archivos).
    static func claveDeNombre(_ nombre: String) -> String {
        nombre.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    /// Comprime (o descomprime, según `sentido`) un lote. Con `anotar`, apunta en `r.archivos` cada archivo cambiado.
    /// Devuelve false solo si una prueba pidió abortar (simula que la app se cerró de golpe).
    private static func procesar(_ lote: Lote, sentido: Sentido = .comprimir, anotar: Bool = false, _ r: inout Resultado,
                                 cancelado: () -> Bool = { false }, enUso: () -> String?, simular: Simulacion?) -> Bool {
        let nombreTemporal = prefijoTemporal + UUID().uuidString
        let temporal = lote.temporal + "/" + nombreTemporal
        let temporalReal = lote.temporalReal + "/" + nombreTemporal
        var carpetas = FechasDeCarpetas()
        carpetas.anotar(lote.raiz)
        guard mkdir(temporal, 0o700) == 0 else {
            r.fallos.append("No pude crear una carpeta temporal en \(Formato.rutaCorta(lote.temporal)) (\(String(cString: strerror(errno)))).")
            return true
        }
        // Qué copia es de qué archivo y qué permisos tenía: si la app se cerrara a mitad, sirve para comprobar las copias
        // que queden y para devolverle los suyos a una que ya estuviera en su sitio (ver `recogerRestos`).
        var manifiesto = ""
        for (k, casilla) in lote.casillas.enumerated() {
            for cand in casilla { manifiesto += Self.lineaDeManifiesto("\(k)/\(Rutas.nombre(cand.ruta))", cand.estado.modo, cand.ruta) }
        }
        guard FileManager.default.createFile(atPath: temporal + "/lote.txt", contents: Data(manifiesto.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            rmdir(temporal)
            r.fallos.append("No pude preparar la carpeta temporal en \(Formato.rutaCorta(lote.temporal)).")
            return true
        }

        // 1. Copias comprimidas con LZFSE Tipo 12 nativo (o descomprimidas en streaming), en paralelo acotado y síncrono.
        var tareas: [(cand: Candidato, copia: String)] = []
        for (k, casilla) in lote.casillas.enumerated() {
            let carpeta = temporal + "/\(k)"
            guard mkdir(carpeta, 0o700) == 0 else { continue }
            for cand in casilla {
                tareas.append((cand, carpeta + "/" + Rutas.nombre(cand.ruta)))
            }
        }
        final class EstadoLote: @unchecked Sendable {
            let candado = NSLock()
            var siguiente = 0
            var estados: [ResultadoCopia]
            init(count: Int) { estados = Array(repeating: .fallo, count: count) }
        }
        let cajaCopias = EstadoLote(count: tareas.count)
        let limiteHilos = min(tareas.count, min(max(1, ProcessInfo.processInfo.activeProcessorCount / 2), 4))
        if limiteHilos <= 1 {
            for (idx, t) in tareas.enumerated() {
                if cancelado() {
                    cajaCopias.estados[idx] = .fallo
                    continue
                }
                cajaCopias.estados[idx] = sentido == .comprimir
                    ? comprimirArchivoLZFSEInterno(origen: t.cand.ruta, destino: t.copia, estadoEsperado: t.cand.estado, cancelado: cancelado)
                    : descomprimirArchivoNativo(origen: t.cand.ruta, destino: t.copia, estadoEsperado: t.cand.estado, cancelado: cancelado)
            }
        } else {
            DispatchQueue.concurrentPerform(iterations: limiteHilos) { _ in
                while true {
                    cajaCopias.candado.lock()
                    let idx = cajaCopias.siguiente
                    if idx < tareas.count { cajaCopias.siguiente += 1 }
                    cajaCopias.candado.unlock()
                    guard idx < tareas.count else { break }
                    let t = tareas[idx]
                    let res: ResultadoCopia
                    if cancelado() {
                        res = .fallo
                    } else {
                        res = sentido == .comprimir
                            ? comprimirArchivoLZFSEInterno(origen: t.cand.ruta, destino: t.copia, estadoEsperado: t.cand.estado, cancelado: cancelado)
                            : descomprimirArchivoNativo(origen: t.cand.ruta, destino: t.copia, estadoEsperado: t.cand.estado, cancelado: cancelado)
                    }
                    cajaCopias.candado.lock()
                    cajaCopias.estados[idx] = res
                    cajaCopias.candado.unlock()
                }
            }
        }

        var copias: [(cand: Candidato, copia: String)] = []
        for (idx, t) in tareas.enumerated() {
            switch cajaCopias.estados[idx] {
            case .cambio:
                r.cambiaron += 1
                unlink(t.copia)
                continue
            case .noComprime:
                r.noSeDejaron += 1
                unlink(t.copia)
                continue
            case .fallo:
                unlink(t.copia)
                if !cancelado() {
                    r.fallos.append("\(Formato.rutaCorta(t.cand.ruta)): no pude crear su copia comprimida; lo dejé como estaba.")
                }
                continue
            case .hecha:
                switch simular?(.copiado, t.cand.ruta) ?? .seguir {
                case .abortar: return false
                case .fallar: unlink(t.copia)
                case .seguir: break
                }
                copias.append(t)
            }
        }

        // Por si acaso: dos copias que son el mismo archivo (dos nombres que el disco toma por el mismo) no valen para
        // ninguno de los dos originales. Se dejan los dos como estaban.
        var porInodo: [UInt64: Int] = [:]
        for (_, copia) in copias {
            if let e = EstadoArchivo(ruta: copia) { porInodo[e.inodo, default: 0] += 1 }
        }
        let cruzadas = Set(porInodo.filter { $0.value > 1 }.keys)
        if !cruzadas.isEmpty {
            var sobran: [String] = []
            copias.removeAll { x in
                guard let e = EstadoArchivo(ruta: x.copia), cruzadas.contains(e.inodo) else { return false }
                r.fallos.append("\(Formato.rutaCorta(x.cand.ruta)): otro archivo con un nombre casi igual (solo cambian mayúsculas o tildes) se cruzó con él al copiarlo; lo dejé como estaba.")
                sobran.append(x.copia)
                return true
            }
            // La copia que compartían no sirve para ninguno: se borra (los originales siguen en su sitio, sin tocar).
            for copia in sobran { unlink(copia) }
        }

        // 2. Comprobar cada copia.
        var listas: [(cand: Candidato, copia: String, estado: EstadoArchivo)] = []
        for (cand, copia) in copias {
            switch comprobar(cand, copia, sentido: sentido) {
            case .cambio:
                r.cambiaron += 1
                unlink(copia)
            case .bien(let estado):
                switch simular?(.verificado, cand.ruta) ?? .seguir {
                case .abortar: return false
                case .fallar: unlink(copia)
                case .seguir: listas.append((cand, copia, estado))
                }
            case .noComprime:
                r.noSeDejaron += 1
                unlink(copia)
            case .distinta(let motivo):
                r.fallos.append("\(Formato.rutaCorta(cand.ruta)): \(motivo); lo dejé como estaba.")
                unlink(copia)
            }
        }

        // 3. Cambiar cada original por su copia, si nadie lo tiene abierto ni lo cambió.
        if listas.contains(where: { $0.cand.privadoSDK != nil }), let quien = enUso() {
            r.enUsoPor = quien
            for x in listas { unlink(x.copia) }
            listas = []
        }
        let antes = ArchivosAbiertos.ahora()
        if !antes.leidos && !listas.isEmpty {
            r.fallos.append("No pude ver qué archivos estaban abiertos; dejé \(listas.count) como estaban.")
            for x in listas { unlink(x.copia) }
            listas = []
        }
        var cambiados: [(cand: Candidato, copia: String, estado: EstadoArchivo)] = []
        var devueltas: [Devuelta] = []
        for x in listas {
            // macOS no deja cambiar archivos de esta app (falta «Gestión de apps»): lo que queda del lote, como estaba.
            if r.sinPermiso {
                unlink(x.copia)
                continue
            }
            if antes.hayAbierto(rutaReal: x.cand.rutaReal) != nil {
                r.abiertos += 1
                unlink(x.copia)
                continue
            }
            guard let ahora = EstadoArchivo(ruta: x.cand.ruta), ahora.sinCambios(desde: x.cand.estado) else {
                r.cambiaron += 1
                unlink(x.copia)
                continue
            }
            if let reservado = x.cand.privadoSDK {
                guard !cancelado(), x.estado.ocupa < reservado,
                      let info = Privado.consultar(x.cand.ruta), info.copias <= 1, info.privado >= reservado else {
                    r.cambiaron += 1
                    unlink(x.copia)
                    continue
                }
            }
            carpetas.anotar(Rutas.padre(x.cand.ruta))
            // Mientras el intercambio se pueda deshacer, la copia no se deja escribir: lo que alguien escribiera en ella
            // justo antes de devolver el original se quedaría fuera de tu archivo (un programa que añade una línea recibe
            // un error durante unos milisegundos). Recupera sus permisos al terminar (`ponerPermisos`).
            guard Self.quitarEscritura(x.copia, x.estado.modo) else {
                r.fallos.append("\(Formato.rutaCorta(x.cand.ruta)): no pude preparar su copia (\(String(cString: strerror(errno)))); lo dejé como estaba.")
                unlink(x.copia)
                continue
            }
            switch simular?(.antesDeCambiar, x.cand.ruta) ?? .seguir {
            case .abortar: return false
            case .fallar:
                unlink(x.copia)
                continue
            case .seguir: break
            }
            guard renamex_np(x.copia, x.cand.ruta, UInt32(RENAME_SWAP)) == 0 else {
                let codigo = errno
                unlink(x.copia)
                // Dentro de una app, EPERM o EACCES es el permiso «Gestión de apps» (macOS 13 y siguientes): se para aquí.
                if lote.temporal != lote.raiz && (codigo == EPERM || codigo == EACCES) {
                    r.sinPermiso = true
                    continue
                }
                r.fallos.append("\(Formato.rutaCorta(x.cand.ruta)): no pude cambiarlo por la copia (\(String(cString: strerror(codigo)))); lo dejé como estaba.")
                continue
            }
            // Ahora el original está en `x.copia` y la copia comprimida, en su sitio.
            var deshacer = false
            switch simular?(.cambiado, x.cand.ruta) ?? .seguir {
            case .abortar: return false
            case .fallar: deshacer = true
            case .seguir: break
            }
            // Si alguien escribió en el original justo durante el intercambio, la copia ya no vale.
            if deshacer || !(EstadoArchivo(ruta: x.copia)?.mismoContenido(que: x.cand.estado) ?? false) {
                if !deshacer { r.cambiaron += 1 }
                devolver(x, &r, &devueltas)
                continue
            }
            cambiados.append(x)
        }

        // 4. Volver a mirar lo abierto: quien abrió el original antes del intercambio lo sigue teniendo (en la carpeta
        //    temporal). Nadie más puede llegar a él: su nombre de siempre ya es la copia comprimida.
        let despues = ArchivosAbiertos.ahora()
        for x in cambiados {
            switch simular?(.antesDeBorrar, x.cand.ruta) ?? .seguir {
            case .abortar: return false
            case .fallar:
                devolver(x, &r, &devueltas)
                continue
            case .seguir: break
            }
            let enTemporal = temporalReal + x.copia.dropFirst(temporal.count)
            if !despues.leidos || despues.hayAbierto(rutaReal: enTemporal) != nil {
                r.abiertos += 1
                devolver(x, &r, &devueltas)
                continue
            }
            guard EstadoArchivo(ruta: x.copia)?.mismoContenido(que: x.cand.estado) ?? false else {
                r.cambiaron += 1
                devolver(x, &r, &devueltas)
                continue
            }
            guard unlink(x.copia) == 0 else {
                devolver(x, &r, &devueltas)
                continue
            }
            // Ya no hay vuelta atrás: la copia, en su sitio, recupera los permisos del original.
            if !Self.ponerPermisos(x.cand.ruta, inodo: x.estado.inodo, modo: x.cand.estado.modo) {
                r.fallos.append("\(Formato.rutaCorta(x.cand.ruta)): quedó comprimido, pero no pude devolverle sus permisos (\(String(x.cand.estado.modo & 0o7777, radix: 8))); pónselos desde la Terminal con «chmod \(String(x.cand.estado.modo & 0o7777, radix: 8))».")
            }
            let ocupa = EstadoArchivo(ruta: x.cand.ruta)?.ocupa ?? x.cand.estado.ocupa
            let ahorro = max(0, x.cand.recuperable - ocupa)
            r.comprimidos += 1
            r.ahorro += ahorro
            r.aumento += max(0, ocupa - x.cand.estado.ocupa)
            if anotar { r.archivos.append(x.cand.ruta) }
            let suma = r.porRaiz[lote.raiz] ?? (0, 0)
            r.porRaiz[lote.raiz] = (suma.archivos + 1, suma.ahorro + ahorro)
        }

        // 5. Las copias comprimidas de lo que se devolvió a su sitio se borran si nadie las abrió entretanto (por su
        //    nombre de siempre, mientras estuvieron en su sitio) ni cambiaron; si no, se quedan y se avisa.
        if !devueltas.isEmpty {
            let fin = ArchivosAbiertos.ahora()
            for d in devueltas {
                let real = temporalReal + d.ruta.dropFirst(temporal.count)
                let ahora = EstadoArchivo(ruta: d.ruta)
                if let ahora, !ahora.mismoContenido(que: d.estado) {
                    // Alguien escribió en la copia mientras estuvo en su sitio: eso no está en tu archivo.
                    r.fallos.append(Self.escritoEnElResto(d.original, resto: d.ruta))
                } else if fin.leidos && fin.hayAbierto(rutaReal: real) == nil && ahora != nil {
                    unlink(d.ruta)
                }
            }
        }

        // 6. Quitar la carpeta temporal (sin borrar nada que no sea de este lote) y devolver sus fechas a las carpetas.
        //    Si queda algo (una versión que no se pudo devolver o una copia que alguien abrió), se queda con su
        //    manifiesto: la próxima vez se borra lo que esté repetido y lo demás se vuelve a avisar.
        let vacias = lote.casillas.indices.map { rmdir(temporal + "/\($0)") == 0 || errno == ENOENT }
        if vacias.allSatisfy({ $0 }) {
            unlink(temporal + "/lote.txt")
            rmdir(temporal)
        } else {
            r.fallos.append("Dejé algunos archivos en \(Formato.rutaCorta(temporal)) para no perder nada; la próxima vez que limpie borraré los que estén repetidos.")
        }
        carpetas.restaurar()
        return true
    }

    /// Deshace el intercambio: el original (que está en la carpeta temporal, en `x.copia`) vuelve a su sitio. Solo si en
    /// su sitio sigue la copia comprimida sin cambios: si un programa la reemplazó o escribió en ella, no se toca nada y
    /// se avisa (no se pierde ninguno de los dos). La copia, que queda en la carpeta temporal, se apunta en `devueltas`
    /// para borrarla al final del lote si nadie la abrió entretanto.
    private static func devolver(_ x: (cand: Candidato, copia: String, estado: EstadoArchivo), _ r: inout Resultado,
                                 _ devueltas: inout [Devuelta]) {
        guard let enSuSitio = EstadoArchivo(ruta: x.cand.ruta), enSuSitio.mismoContenido(que: x.estado),
              renamex_np(x.copia, x.cand.ruta, UInt32(RENAME_SWAP)) == 0 else {
            r.fallos.append("\(Formato.rutaCorta(x.cand.ruta)): cambió mientras lo comprimía; guardé la versión anterior en \(Formato.rutaCorta(x.copia)).")
            return
        }
        devueltas.append(Devuelta(ruta: x.copia, estado: x.estado, original: x.cand.ruta))
    }

    /// Lo que quedó en la carpeta temporal al deshacer un intercambio (la copia comprimida, o el clon al unir): se borra
    /// al final si nadie lo abrió ni lo cambió. `original` es la ruta de tu archivo.
    struct Devuelta {
        let ruta: String
        let estado: EstadoArchivo
        let original: String
    }

    /// El aviso de cuando alguien escribió en la copia (o el clon) justo mientras estuvo en el sitio de tu archivo y se
    /// devolvió el original: tu archivo tiene todo lo de antes, pero no eso, que se queda en la carpeta temporal.
    static func escritoEnElResto(_ original: String, resto: String) -> String {
        "\(Formato.rutaCorta(original)): recibió escrituras justo mientras lo cambiaba y lo dejé como estaba; lo que se escribió en ese momento quedó en \(Formato.rutaCorta(resto)). Revísalo: puede que a tu archivo le falte eso."
    }

    /// Quita a la copia (o al clon) los permisos de escritura antes del intercambio (ver `comprimir`, paso 3). Si ya no
    /// los tenía, no hace nada.
    static func quitarEscritura(_ ruta: String, _ modo: UInt16) -> Bool {
        let sinEscritura = modo & 0o7777 & ~0o222
        return sinEscritura == modo & 0o7777 || chmod(ruta, sinEscritura) == 0
    }

    /// Devuelve a lo que está en `ruta` los permisos `modo`, solo si sigue siendo ese archivo (`inodo`): se abre y se le
    /// cambian a lo abierto, así no se toca otro archivo que alguien acabe de poner en su sitio.
    static func ponerPermisos(_ ruta: String, inodo: UInt64, modo: UInt16) -> Bool {
        let fd = open(ruta, O_RDONLY | O_NOFOLLOW)
        if fd >= 0 {
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_ino == inodo else { return false }
            return st.st_mode & 0o7777 == modo & 0o7777 || fchmod(fd, modo & 0o7777) == 0
        }
        // Sin permiso de lectura no se puede abrir: se comprueba por la ruta.
        var st = stat()
        guard lstat(ruta, &st) == 0, st.st_ino == inodo, st.st_mode & S_IFMT == S_IFREG else { return false }
        return chmod(ruta, modo & 0o7777) == 0
    }

    private enum Comprobacion {
        case bien(EstadoArchivo)
        /// El original cambió o ya no está (alguien lo usó mientras tanto): se deja.
        case cambio
        /// ditto no la comprimió (no ganaba bastante) o no ocupa menos.
        case noComprime
        case distinta(String)
    }

    /// Comprueba la copia comprimida (o, al deshacerlo, la descomprimida) de un candidato y le pone sus fechas y atributos.
    private static func comprobar(_ cand: Candidato, _ copia: String, sentido: Sentido = .comprimir) -> Comprobacion {
        let o = cand.estado
        let comprimida = UInt32(UF_COMPRESSED)
        guard let ahora = EstadoArchivo(ruta: cand.ruta), ahora.sinCambios(desde: o) else { return .cambio }
        guard var n = EstadoArchivo(ruta: copia), n.esRegular else { return .distinta("no pude crear su copia") }
        switch sentido {
        case .comprimir: guard n.banderas & comprimida != 0, n.ocupa < o.ocupa else { return .noComprime }
        case .descomprimir: guard n.banderas & comprimida == 0 else { return .distinta("no se pudo descomprimir") }
        }
        guard n.tamano == o.tamano else { return .distinta("la copia no mide lo mismo") }
        // La copia se crea con el grupo de la carpeta temporal (la de las apps está en tu carpeta, con «staff»; las apps
        // de /Applications suelen ser de «admin» o «wheel»): se le pone el dueño/grupo del original.
        if (n.grupo != o.grupo || n.dueno != o.dueno) && (n.dueno == o.dueno || geteuid() == 0) {
            let nuevoDueno = geteuid() == 0 ? o.dueno : uid_t.max
            guard lchown(copia, nuevoDueno, o.grupo) == 0, let otra = EstadoArchivo(ruta: copia) else {
                return .distinta("no pude ponerle a la copia el mismo dueño o grupo")
            }
            n = otra
        }
        guard n.dueno == o.dueno, n.grupo == o.grupo else { return .distinta("la copia no tiene el mismo dueño") }
        guard mismoContenido(cand.ruta, copia, tamano: o.tamano) else {
            // Si el original cambió mientras se leía, no es que la copia esté mal.
            return EstadoArchivo(ruta: cand.ruta)?.sinCambios(desde: o) ?? false ? .distinta("la copia no es idéntica") : .cambio
        }
        // Después de leerla (leer cambia la fecha de acceso): permisos de escritura temporales para copiar xattrs/ACL
        // incluso si el original era solo lectura (0444), luego permisos finales, y por último fechas.
        chmod(copia, 0o600)
        guard igualarAtributos(de: cand.ruta, en: copia) else { return .distinta("no pude copiarle sus atributos extendidos") }
        guard igualarACL(de: cand.ruta, en: copia) else { return .distinta("no pude copiarle sus permisos (ACL)") }
        chmod(copia, o.modo & 0o7777)
        let esperada = sentido == .comprimir ? comprimida : 0
        let banderasExtras = o.banderas & ~comprimida
        if banderasExtras != 0 {
            guard lchflags(copia, banderasExtras | esperada) == 0 else {
                return .distinta("no pude copiarle sus banderas")
            }
        }
        guard ponerFechas(copia, o) else { return .distinta("no pude ponerle sus fechas") }
        // Las mismas banderas que el original, salvo la de la compresión, que es la que cambia.
        guard let f = EstadoArchivo(ruta: copia), f.banderas & comprimida == esperada,
              f.banderas & ~comprimida == banderasExtras, f.modo == o.modo, f.tamano == o.tamano,
              f.modificado == o.modificado, f.creado == o.creado else {
            return .distinta("la copia no quedó con los mismos permisos, banderas o fechas")
        }
        return .bien(f)
    }

    /// Los dos archivos tienen el mismo contenido, comparando bloques de 1 MiB (sin llenar la memoria caché).
    static func mismoContenido(_ a: String, _ b: String, tamano: Int64) -> Bool {
        let fa = open(a, O_RDONLY | O_NOFOLLOW)
        guard fa >= 0 else { return false }
        defer { close(fa) }
        let fb = open(b, O_RDONLY | O_NOFOLLOW)
        guard fb >= 0 else { return false }
        defer { close(fb) }
        _ = fcntl(fa, F_NOCACHE, 1)
        _ = fcntl(fb, F_NOCACHE, 1)
        let bloque = 1 << 20
        var ba = [UInt8](repeating: 0, count: bloque)
        var bb = [UInt8](repeating: 0, count: bloque)
        var total: Int64 = 0
        while true {
            let na = leerTodo(fa, &ba)
            let nb = leerTodo(fb, &bb)
            guard na >= 0, na == nb else { return false }
            if na == 0 { return total == tamano }
            guard memcmp(ba, bb, na) == 0 else { return false }
            total += Int64(na)
        }
    }

    /// Lee hasta llenar el búfer o llegar al final (read puede devolver menos). -1 si falla.
    private static func leerTodo(_ fd: Int32, _ buf: inout [UInt8]) -> Int {
        var hecho = 0
        let n = buf.count
        while hecho < n {
            let r = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + hecho, n - hecho) }
            if r < 0 { if errno == EINTR { continue }; return -1 }
            if r == 0 { break }
            hecho += r
        }
        return hecho
    }

    /// Los atributos extendidos de un archivo (sin los de la compresión, que el sistema oculta).
    static func atributos(_ ruta: String) -> [String: [UInt8]]? {
        let largo = listxattr(ruta, nil, 0, XATTR_NOFOLLOW)
        guard largo >= 0 else { return nil }
        guard largo > 0 else { return [:] }
        var nombres = [CChar](repeating: 0, count: largo)
        guard listxattr(ruta, &nombres, largo, XATTR_NOFOLLOW) == largo else { return nil }
        var r: [String: [UInt8]] = [:]
        for parte in nombres.split(separator: 0) {
            let nombre = String(decoding: parte.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let tam = getxattr(ruta, nombre, nil, 0, 0, XATTR_NOFOLLOW)
            guard tam >= 0 else { return nil }
            var valor = [UInt8](repeating: 0, count: tam)
            guard tam == 0 || getxattr(ruta, nombre, &valor, tam, 0, XATTR_NOFOLLOW) == tam else { return nil }
            r[nombre] = valor
        }
        return r
    }

    /// Deja en la copia los mismos atributos extendidos que el original. ditto los copia, pero reescribe la cuarentena
    /// (com.apple.quarantine) con otra fecha y sin la app que lo descargó: se le pone la original. Los de la compresión
    /// y el «resource fork» no se tocan nunca; si el original tiene uno, no se comprime.
    ///
    /// La procedencia (com.apple.provenance) la pone el propio macOS a cada archivo nuevo con la del programa que lo crea, y
    /// nadie la puede cambiar ni quitar (setxattr y removexattr dicen que sí, pero no cambia nada): la copia queda con la
    /// de LimpiadorMac, como cualquier archivo que escribe un programa (una app que se actualiza sola, Homebrew…). No dice
    /// nada del contenido ni de la firma, así que no se compara; todos los demás atributos, sí.
    static func igualarAtributos(de origen: String, en copia: String) -> Bool {
        guard let todosA = atributos(origen), let todosB = atributos(copia) else { return false }
        let intocables: Set<String> = ["com.apple.decmpfs", "com.apple.ResourceFork"]
        guard todosA.keys.allSatisfy({ !intocables.contains($0) }) else { return false }
        let a = todosA.filter { !delSistema.contains($0.key) }
        var b = todosB.filter { !delSistema.contains($0.key) }
        if a == b { return true }
        for (nombre, valor) in a where b[nombre] != valor {
            guard setxattr(copia, nombre, valor, valor.count, 0, XATTR_NOFOLLOW) == 0 else { return false }
        }
        for nombre in b.keys where a[nombre] == nil && !intocables.contains(nombre) {
            guard removexattr(copia, nombre, XATTR_NOFOLLOW) == 0 else { return false }
        }
        b = (atributos(copia) ?? [:]).filter { !delSistema.contains($0.key) }
        return a == b
    }

    /// Atributos extendidos que gestiona el propio macOS y ningún programa puede poner ni quitar (ver `igualarAtributos`).
    static let delSistema: Set<String> = ["com.apple.provenance", "com.apple.macl"]

    /// Deja en la copia la misma lista de control de acceso (ACL) que el original; si el original no tiene, se la quita
    /// (un clon trae la de su fuente).
    static func igualarACL(de origen: String, en copia: String) -> Bool {
        func texto(_ ruta: String) -> String? {
            guard let acl = acl_get_link_np(ruta, ACL_TYPE_EXTENDED) else {
                // Solo ENOENT significa «sin ACL»; otros errores (EACCES/EPERM/ENOMEM) no deben borrar la ACL existente.
                return errno == ENOENT ? "" : nil
            }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            guard let t = acl_to_text(acl, nil) else { return nil }
            defer { acl_free(UnsafeMutableRawPointer(t)) }
            return String(cString: t)
        }
        guard let a = texto(origen) else { return false }
        if texto(copia) == a { return true }
        if a.isEmpty {
            // Una ACL vacía quita la que tenga.
            guard let vacia = acl_init(0) else { return false }
            defer { acl_free(UnsafeMutableRawPointer(vacia)) }
            guard acl_set_link_np(copia, ACL_TYPE_EXTENDED, vacia) == 0 else { return false }
            return texto(copia) == ""
        }
        guard let acl = acl_get_link_np(origen, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard acl_set_link_np(copia, ACL_TYPE_EXTENDED, acl) == 0 else { return false }
        return texto(copia) == a
    }

    /// Pone a la copia las fechas de creación, modificación y acceso del original (ditto no conserva la de creación).
    static func ponerFechas(_ ruta: String, _ o: EstadoArchivo) -> Bool {
        var lista = attrlist()
        lista.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        lista.commonattr = attrgroup_t(UInt32(ATTR_CMN_CRTIME) | UInt32(ATTR_CMN_MODTIME) | UInt32(ATTR_CMN_ACCTIME))
        // En el orden de los atributos: creación, modificación, acceso.
        var tiempos = [o.creado.ts, o.modificado.ts, o.accedido.ts]
        return tiempos.withUnsafeMutableBytes { setattrlist(ruta, &lista, $0.baseAddress, $0.count, UInt32(FSOPT_NOFOLLOW)) } == 0
    }

    /// Si una compresión se cortó (la app se cerró de golpe, se colgó o se apagó el Mac), en la raíz queda su carpeta
    /// temporal con copias que sobran: el original de cada una sigue en su sitio (comprimido o no). Se borra cada copia
    /// cuyo original existe y tiene el mismo contenido; las demás se dejan donde están y se devuelven, para avisar. Nunca
    /// se borra una sin comprobarla. Y si se cortó con una copia ya en su sitio y sin permiso de escritura (paso 3), se le
    /// devuelven los permisos del original, apuntados en el manifiesto.
    static func recogerRestos(en raiz: String) -> [String] {
        var guardadas: [String] = []
        let fm = FileManager.default
        let raizReal = Rutas.real(URL(fileURLWithPath: raiz))
        let esDeApps = raizReal == Rutas.real(URL(fileURLWithPath: temporalesDeApps))
        // Un corte durante una compresión en /tmp solo permite recuperar el
        // lote registrado. Nunca examinar una carpeta temporal ajena o en uso.
        var biblioteca: BibliotecaDePrueba?
        if raiz.hasPrefix(Rutas.tmp + "/"), !Seguridad.sePuedeModificar(URL(fileURLWithPath: raiz)), !esDeApps {
            guard raiz == raizReal, raicesApuntadas().contains(raiz),
                  let primera = raiz.dropFirst(Rutas.tmp.count + 1).split(separator: "/").first else { return [] }
            let sesion = Rutas.tmp + "/" + primera
            guard let tipo = BibliotecaDePrueba.reconocer(raiz, sesion: sesion),
                  BibliotecaDePrueba.inactiva(sesion, procesos: Procesos.capturar()) else { return [] }
            biblioteca = tipo
        }
        func rutaPermitida(_ ruta: String) -> Bool {
            let real = Rutas.real(URL(fileURLWithPath: ruta))
            if esDeApps { return Seguridad.sePuedeModificar(URL(fileURLWithPath: real), apps: true) }
            if let biblioteca {
                guard real == ruta, ruta.hasPrefix(raizReal + "/"),
                      biblioteca.extensiones.contains((ruta as NSString).pathExtension.lowercased()),
                      BibliotecaDePrueba.propio(ruta, carpeta: false) else { return false }
                let partes = ruta.dropFirst(raizReal.count + 1).split(separator: "/")
                guard !partes.contains(where: { $0.hasPrefix(".") || Seguridad.nombreProtegido(String($0)) }) else { return false }
                return biblioteca != .distribucion || (partes.count == 1 && ["system.img", "vendor.img"].contains(Rutas.nombre(ruta)))
            }
            return real.hasPrefix(raizReal + "/") && Seguridad.sePuedeModificar(URL(fileURLWithPath: real))
        }
        for n in (try? fm.contentsOfDirectory(atPath: raiz)) ?? [] where esCarpetaTemporal(n) {
            let carpeta = raiz + "/" + n
            var st = stat()
            // Solo confiamos en carpetas temporales creadas con permisos exclusivos del usuario (0o700).
            guard lstat(carpeta, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid(),
                  st.st_mode & 0o077 == 0 else { continue }
            var stMan = stat()
            let rutaManifiesto = carpeta + "/lote.txt"
            let manifiestoOk = lstat(rutaManifiesto, &stMan) == 0 && (stMan.st_mode & S_IFMT) == S_IFREG && stMan.st_uid == getuid()
            let manifiesto = manifiestoOk ? leerManifiesto(carpeta) : [:]
            for m in manifiesto.values where rutaPermitida(m.ruta) {
                if let modo = m.modo { devolverEscritura(m.ruta, modo: modo) }
            }
            var quedan = 0
            for casilla in (try? fm.contentsOfDirectory(atPath: carpeta)) ?? [] where casilla != "lote.txt" {
                let dentro = carpeta + "/" + casilla
                var sub = stat()
                guard lstat(dentro, &sub) == 0, sub.st_mode & S_IFMT == S_IFDIR, sub.st_uid == getuid() else {
                    quedan += 1
                    continue
                }
                for archivo in (try? fm.contentsOfDirectory(atPath: dentro)) ?? [] {
                    let copia = dentro + "/" + archivo
                    if let original = manifiesto[casilla + "/" + archivo]?.ruta, rutaPermitida(original),
                       let e = EstadoArchivo(ruta: copia), e.esRegular,
                       let o = EstadoArchivo(ruta: original), o.esRegular, o.inodo != e.inodo,
                       o.tamano == e.tamano,
                       (o.banderas & (banderasProhibidas & ~UInt32(UF_COMPRESSED))) == 0,
                       mismoContenido(original, copia, tamano: e.tamano) {
                        unlink(copia)
                    } else {
                        guardadas.append(copia)
                        quedan += 1
                    }
                }
                rmdir(dentro)
            }
            if quedan == 0 {
                unlink(rutaManifiesto)
                rmdir(carpeta)
            }
        }
        return guardadas
    }

    /// «.limpiador-<UUID>»: una carpeta temporal de una compresión.
    static func esCarpetaTemporal(_ nombre: String) -> Bool {
        nombre.hasPrefix(prefijoTemporal) && UUID(uuidString: String(nombre.dropFirst(prefijoTemporal.count))) != nil
    }

    /// Una carpeta de trabajo de LimpiadorMac, con lo que deja una compresión o una unión que se cortó: «.limpiador-<UUID>»
    /// (en la raíz que se comprime) o las de comprimir apps y unir copias (en Application Support/LimpiadorMac). No son
    /// archivos tuyos ni copias que unir: el índice no las ofrece y la próxima limpieza las recoge.
    static func esCarpetaDeTrabajo(nombre: String, ruta: String) -> Bool {
        if nombre.hasPrefix(prefijoTemporal) { return esCarpetaTemporal(nombre) }
        guard nombre == "comprimiendo" || nombre == "uniendo" else { return false }
        return ruta == temporalesDeApps || ruta == Clonador.carpetaTemporal
    }

    /// Hay alguna carpeta temporal de una compresión en esa raíz.
    static func tieneRestos(_ raiz: String) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: raiz)) ?? []).contains(where: esCarpetaTemporal)
    }

    // MARK: Restos de lo que se cortó

    /// Una línea del manifiesto de una carpeta temporal («lote.txt»): qué es cada archivo de dentro (`clave`), los permisos
    /// que tenía el archivo de tu carpeta y su ruta.
    static func lineaDeManifiesto(_ clave: String, _ modo: UInt16, _ ruta: String) -> String {
        "\(clave)\t\(String(modo & 0o7777, radix: 8))\t\(ruta)\n"
    }

    /// Lee el manifiesto de una carpeta temporal: por cada archivo de dentro, la ruta del tuyo y sus permisos. Los de antes
    /// no apuntaban los permisos («clave<tab>ruta»): entonces `modo` es nil.
    static func leerManifiesto(_ carpeta: String) -> [String: (ruta: String, modo: UInt16?)] {
        var r: [String: (ruta: String, modo: UInt16?)] = [:]
        guard let texto = try? String(contentsOfFile: carpeta + "/lote.txt", encoding: .utf8) else { return r }
        for linea in texto.split(separator: "\n") {
            let partes = linea.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard partes.count >= 2 else { continue }
            if partes.count == 3, (1...6).contains(partes[1].count), partes[1].allSatisfy({ ("0"..."7").contains($0) }),
               let modo = UInt16(partes[1], radix: 8), partes[2].hasPrefix("/") {
                r[partes[0]] = (partes[2], modo)
            } else {
                r[partes[0]] = (partes.dropFirst().joined(separator: "\t"), nil)
            }
        }
        return r
    }

    /// Si lo que hay en `ruta` es tuyo y tiene los permisos `modo` sin los de escritura (como lo deja el paso 3 mientras
    /// el intercambio se puede deshacer), se le devuelve escritura solo al propietario (nunca se añade g+w ni o+w para
    /// impedir escaladas de permisos desde un manifiesto manipulado).
    static func devolverEscritura(_ ruta: String, modo: UInt16) {
        let completo = modo & 0o7777
        // Nunca otorgar permisos de escritura a grupo ni a otros desde la recuperación de restos, pero sí devolver
        // siempre la escritura al propietario aunque el archivo original tuviera 0o664/0o775.
        guard completo & 0o200 != 0 else { return }
        let seguro = (completo & ~0o022) | 0o200
        var st = stat()
        guard lstat(ruta, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_mode & 0o7777 == completo & ~0o222 else { return }
        _ = ponerPermisos(ruta, inodo: st.st_ino, modo: seguro)
    }

    /// Dónde se apuntan las raíces en las que hay (o puede haber) carpetas temporales de una compresión: así la próxima
    /// limpieza recoge sus restos aunque la app se cerrara de golpe y ya no quede nada que comprimir allí.
    private static var registroDeRaices: String {
        Rutas.enHome("Library/Application Support/LimpiadorMac/comprimiendo-en.txt").path
    }

    static func raicesApuntadas() -> [String] {
        ((try? String(contentsOfFile: registroDeRaices, encoding: .utf8)) ?? "").split(separator: "\n")
            .map(String.init).filter { $0.hasPrefix("/") }
    }

    private static func guardarRaices(_ raices: [String]) {
        let ruta = registroDeRaices
        guard !raices.isEmpty else {
            unlink(ruta)
            return
        }
        try? FileManager.default.createDirectory(atPath: Rutas.padre(ruta), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? Data((raices.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: ruta), options: .atomic)
    }

    private static func apuntarRaices(_ raices: [String]) {
        guard !raices.isEmpty else { return }
        let ya = raicesApuntadas()
        let nuevas = raices.filter { !ya.contains($0) }
        if !nuevas.isEmpty { guardarRaices(ya + nuevas) }
    }

    private static func olvidarRaices(_ raices: [String]) {
        guard !raices.isEmpty else { return }
        let ya = raicesApuntadas()
        let quedan = ya.filter { !raices.contains($0) }
        if quedan != ya { guardarRaices(quedan) }
    }

    /// Recoge lo que dejaron las compresiones que se cortaron: en la carpeta de las apps, en las raíces apuntadas y en
    /// `ademas` (las de lo que se va a comprimir ahora). Las raíces que se quedan sin carpetas temporales dejan de estar
    /// apuntadas. Devuelve lo que se dejó porque no está repetido (para avisar).
    static func recogerTodosLosRestos(ademas: [String] = []) -> [String] {
        var guardadas = recogerRestos(en: temporalesDeApps)
        let apuntadas = raicesApuntadas()
        var vistas: Set<String> = [temporalesDeApps]
        for raiz in apuntadas + ademas where vistas.insert(raiz).inserted {
            guard Seguridad.sePuedeModificar(URL(fileURLWithPath: raiz))
                || (raiz.hasPrefix(Rutas.tmp + "/") && apuntadas.contains(raiz)) else { continue }
            guardadas += recogerRestos(en: raiz)
        }
        olvidarRaices(apuntadas.filter { !tieneRestos($0) })
        return guardadas
    }

    /// Puede haber restos que recoger (una carpeta temporal de apps o raíces apuntadas): para decir qué se está haciendo.
    static var puedeHaberRestos: Bool {
        !raicesApuntadas().isEmpty || ((try? FileManager.default.contentsOfDirectory(atPath: temporalesDeApps)) ?? []).contains(where: esCarpetaTemporal)
    }
}

/// Las fechas de las carpetas que se tocan al comprimir o unir copias (crear la carpeta temporal, intercambiar archivos):
/// se les devuelven al terminar si su contenido sigue teniendo los mismos nombres. Así no parece un uso reciente para las
/// reglas que miran cuándo cambió una carpeta (las conversaciones antiguas, «usado hace poco»…).
struct FechasDeCarpetas {
    private var anotadas: [String: (acceso: timespec, modificacion: timespec, nombres: Set<String>)] = [:]

    mutating func anotar(_ ruta: String) {
        guard anotadas[ruta] == nil else { return }
        var st = stat()
        guard lstat(ruta, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
              let nombres = try? FileManager.default.contentsOfDirectory(atPath: ruta) else { return }
        anotadas[ruta] = (st.st_atimespec, st.st_mtimespec, Set(nombres))
    }

    func restaurar() {
        for (ruta, a) in anotadas {
            guard let ahora = try? FileManager.default.contentsOfDirectory(atPath: ruta), Set(ahora) == a.nombres else { continue }
            var tiempos = [a.acceso, a.modificacion]
            _ = utimensat(AT_FDCWD, ruta, &tiempos, AT_SYMLINK_NOFOLLOW)
        }
    }
}
