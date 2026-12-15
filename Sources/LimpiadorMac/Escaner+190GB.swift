import Darwin
import Foundation

/// Extensiones de análisis de alto impacto (objetivo 190 GB):
/// - Limpieza selectiva de hashes obsoletos en `target/{debug,release}/build/<crate>-<hash>` de Rust sin destruir el build activo.
/// - SDK de Android residual cuando ya no hay Android Studio, AVDs ni proyectos Gradle.
/// - Restos de herramientas dev/IA (Android Studio agent, Azure CLI/Bicep, `agy` duplicado, `antigravity-cli`, cachés
///   `*-node_modules` huérfanas, `manicode`, `.m2/wrapper`, `com.apple.container/kernels`, `Library/Python/<X.Y>`,
///   WAL/.tmp huérfanos en `~/.agentforge`) y Homebrew avanzado (`.git` no-shallow, `postgresql@*` vacío, `var/cache`,
///   casks huérfanos en formato moderno Homebrew 7+).
/// - Cachés de miniaturas de Aerials y piezas de avatares 3D de Zoom.
/// - Sesiones/temporales de CommandCode en `/tmp` descontando clones APFS.
/// - Resto de variante antigua `Antigravity IDE`.
/// - Nuevos grupos de compresión transparente APFS LZFSE sin solapar con `Escaner.swift`.
/// - Deduplicación APFS intra-app en apps propias (`Brave Browser.app`, etc.) y cross-zone segura (Office, Zoom, Homebrew Python).
extension Escaner {

    // MARK: - Constantes y utilidades locales

    private static let unDia190: TimeInterval = 86_400
    private static let minimoDuplicado190: Int64 = 64 * 1024 // 64 KiB
    private static let limiteHuellaCompleta190: Int64 = 128 * 1024 // <= 128 KiB: Huella.parcial ya es SHA-256 completo
    private static let ahorroMinimoCompresion190: Int64 = 5_000_000
    private static let ahorroMinimoIntraApp190: Int64 = 5_000_000

    /// Tipo POSIX de la ruta (`S_IFDIR`, `S_IFREG`, `S_IFLNK`…), sin seguir enlaces simbólicos.
    private static func tipo190(_ ruta: String) -> mode_t? {
        var st = stat()
        return lstat(ruta, &st) == 0 ? (st.st_mode & S_IFMT) : nil
    }

    private static func stat190(_ ruta: String) -> stat? {
        var st = stat()
        return lstat(ruta, &st) == 0 ? st : nil
    }

    private static func esCarpetaReal190(_ ruta: String) -> Bool {
        tipo190(ruta) == S_IFDIR
    }

    /// Carpeta real propiedad del usuario actual (sin seguir enlaces).
    private static func esCarpetaPropia190(_ ruta: String) -> Bool {
        guard let st = stat190(ruta) else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == getuid()
    }

    /// La ruta vive bajo `Rutas.home` sin atravesar enlaces simbólicos intermedios.
    private static func enCasaSinEnlaces190(_ ruta: String) -> Bool {
        let casa = Rutas.home.path
        let casaReal = Rutas.real(Rutas.home)
        let real = Rutas.real(URL(fileURLWithPath: ruta))
        if ruta.hasPrefix(casa + "/") {
            return real == casaReal + String(ruta.dropFirst(casa.count))
        }
        if ruta.hasPrefix(casaReal + "/") {
            return real == ruta
        }
        return false
    }

    private static func hijosNombres190(_ carpeta: String, incluirOcultos: Bool = false) -> [String] {
        let todos = (try? FileManager.default.contentsOfDirectory(atPath: carpeta)) ?? []
        return (incluirOcultos ? todos : todos.filter { !$0.hasPrefix(".") }).sorted()
    }

    private static func tieneResourceFork190(_ ruta: String) -> Bool {
        getxattr(ruta, "com.apple.ResourceFork", nil, 0, 0, XATTR_NOFOLLOW) > 0
    }

    /// Comprueba si existe una app con ese nombre (`"Android Studio.app"`, `"Antigravity.app"`…) en `Seguridad.carpetasDeApps`.
    private static func existeApp190(_ nombreApp: String) -> Bool {
        let objetivo = nombreApp.lowercased()
        for carpeta in Seguridad.carpetasDeApps {
            for h in hijosNombres190(carpeta) {
                if h.lowercased() == objetivo, esCarpetaReal190(carpeta + "/" + h) { return true }
                // También un nivel dentro (p. ej. /Applications/Utilidades).
                let sub = carpeta + "/" + h
                if !h.hasSuffix(".app"), esCarpetaReal190(sub) {
                    for s in hijosNombres190(sub) where s.lowercased() == objetivo && esCarpetaReal190(sub + "/" + s) {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// Comprueba si Android Studio está instalado en este Mac (bundle ID o paquete `.app` en Aplicaciones).
    private static func hayAndroidStudio190(_ c: Contexto) -> Bool {
        if c.apps.bundleIDs.contains("com.google.android.studio") { return true }
        for carpeta in Seguridad.carpetasDeApps {
            for h in hijosNombres190(carpeta) where h.hasSuffix(".app") {
                let ruta = carpeta + "/" + h
                guard esCarpetaReal190(ruta) else { continue }
                if h.lowercased().hasPrefix("android studio") { return true }
                if let info = NSDictionary(contentsOfFile: ruta + "/Contents/Info.plist"),
                   (info["CFBundleIdentifier"] as? String)?.lowercased() == "com.google.android.studio" {
                    return true
                }
            }
        }
        return false
    }

    /// Comprueba si alguno de los comandos dados existe en `c.apps.comandos` o ejecutable en el PATH de la terminal.
    private static func existeAlgunComando190(_ nombres: [String], _ c: Contexto) -> Bool {
        for n in nombres {
            if c.apps.comandos.contains(AppsInstaladas.normalizar(n)) { return true }
        }
        var dirs = c.apps.pathTerminal
        if !Rutas.casaDePrueba {
            dirs += ["/opt/homebrew/bin", "/usr/local/bin"]
        }
        for d in dirs {
            for n in nombres {
                let p = d + "/" + n
                if access(p, X_OK) == 0 && tipo190(Rutas.real(URL(fileURLWithPath: p))) == S_IFREG {
                    return true
                }
            }
        }
        return false
    }

    /// Ruta ejecutable prioritaria de un comando según `c.apps.pathTerminal`.
    private static func primeroEnPath190(_ comando: String, _ c: Contexto) -> String? {
        for d in c.apps.pathTerminal {
            let p = d + "/" + comando
            let real = Rutas.real(URL(fileURLWithPath: p))
            if access(p, X_OK) == 0 && tipo190(real) == S_IFREG { return real }
        }
        return nil
    }

    /// Comprueba si hay algún proyecto que contenga alguno de esos archivos marcadores (`build.gradle`, `pom.xml`, etc.)
    /// en `c.indice.carpetas`, `c.indice.repos` o proyectos de primer nivel en las carpetas habituales de trabajo.
    private static func hayProyectoConArchivo190(_ archivos: [String], _ c: Contexto) -> Bool {
        let home = Rutas.home.path
        let prefixHome = home + "/"
        var candidatas = Set<String>()
        for r in c.indice.repos where r.hasPrefix(prefixHome) { candidatas.insert(r) }
        for r in c.indice.carpetas.keys where r.hasPrefix(prefixHome) {
            let rel = r.dropFirst(prefixHome.count)
            // Saltar Library, carpetas ocultas de caché/herramientas y node_modules para rapidez y evitar falsos positivos.
            if rel.hasPrefix("Library/") || rel.hasPrefix(".") || rel.contains("/node_modules/") || rel.contains("/.git/") {
                continue
            }
            candidatas.insert(r)
        }
        // Incluir también carpetas directas de ubicaciones habituales por si un proyecto pequeño (< 1 MB) no entró al índice.
        let raicesTrabajo = [home, Rutas.enHome("Downloads").path, Rutas.enHome("Desktop").path,
                             Rutas.enHome("Documents").path, Rutas.enHome("Projects").path,
                             Rutas.enHome("Developer").path]
        for base in raicesTrabajo where esCarpetaReal190(base) {
            for h in hijosNombres190(base) where h != "Library" {
                let p = base + "/" + h
                if esCarpetaReal190(p) { candidatas.insert(p) }
            }
        }
        for dir in candidatas {
            for a in archivos where access(dir + "/" + a, F_OK) == 0 { return true }
        }
        return false
    }

    /// Comprueba si `ruta` vive dentro de `node_modules`, `.git` o un submódulo nativo React Native / Expo
    /// (`modules/<modulo>/android`) que no constituye un proyecto Android/Gradle autónomo.
    private static func esSubmoduloAndroid190(_ ruta: String) -> Bool {
        let partes = ruta.split(separator: "/")
        if partes.contains("node_modules") || partes.contains(".git") { return true }
        for i in 0..<partes.count where partes[i] == "modules" {
            if i + 2 < partes.count && partes[i + 2] == "android" { return true }
        }
        return false
    }

    /// Comprueba si existe algún proyecto Android/Gradle autónomo real en el disco: presencia de `gradlew` o de
    /// `settings.gradle` / `settings.gradle.kts` emparejado con `app/build.gradle` / `app/build.gradle.kts`, fuera de
    /// `node_modules`, `.git` y submódulos nativos `modules/*/android/`.
    private static func hayProyectoAndroidGradle190(_ c: Contexto) -> Bool {
        let home = Rutas.home.path
        let prefixHome = home + "/"
        var candidatas = Set<String>()
        for r in c.indice.repos where r.hasPrefix(prefixHome) {
            let rel = r.dropFirst(prefixHome.count)
            if rel.hasPrefix("Library/") || rel.hasPrefix(".") || esSubmoduloAndroid190(r) { continue }
            candidatas.insert(r)
            let subAndroid = r + "/android"
            if esCarpetaReal190(subAndroid) && !esSubmoduloAndroid190(subAndroid) { candidatas.insert(subAndroid) }
        }
        for r in c.indice.carpetas.keys where r.hasPrefix(prefixHome) {
            let rel = r.dropFirst(prefixHome.count)
            if rel.hasPrefix("Library/") || rel.hasPrefix(".") || esSubmoduloAndroid190(r) { continue }
            candidatas.insert(r)
        }
        let raicesTrabajo = [home, Rutas.enHome("Downloads").path, Rutas.enHome("Desktop").path,
                             Rutas.enHome("Documents").path, Rutas.enHome("Projects").path,
                             Rutas.enHome("Developer").path]
        for base in raicesTrabajo where esCarpetaReal190(base) {
            for h in hijosNombres190(base) where h != "Library" {
                let p = base + "/" + h
                if esCarpetaReal190(p), !esSubmoduloAndroid190(p) {
                    candidatas.insert(p)
                    let subAndroid = p + "/android"
                    if esCarpetaReal190(subAndroid) && !esSubmoduloAndroid190(subAndroid) { candidatas.insert(subAndroid) }
                }
            }
        }
        for dir in candidatas {
            if access(dir + "/gradlew", F_OK) == 0 { return true }
            let tieneSettings = access(dir + "/settings.gradle", F_OK) == 0
                || access(dir + "/settings.gradle.kts", F_OK) == 0
            if tieneSettings,
               (access(dir + "/app/build.gradle", F_OK) == 0 || access(dir + "/app/build.gradle.kts", F_OK) == 0) {
                return true
            }
        }
        return false
    }

    /// Mide los bytes privados reales que se liberan al borrar un conjunto de carpetas/archivos, descontando clones APFS
    /// que se comparten con archivos externos y acreditando una sola vez los clones internos cuyas copias están todas dentro.
    private static func bytesPrivadosDeRutas190(_ rutas: [String], maximoPorRuta: Int = 200_000) -> Int64 {
        struct GrupoClon {
            var copiasTotales: UInt32
            var inodos: Set<UInt64>
            var tamanoCompartido: Int64
        }
        var totalPrivado: Int64 = 0
        var clonesInternos: [UInt64: GrupoClon] = [:]

        for ruta in rutas {
            guard let rutaC = strdup(ruta) else { continue }
            defer { free(rutaC) }
            var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
            guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { continue }
            defer { fts_close(fts) }
            var vistos = 0
            while let e = fts_read(fts), vistos < maximoPorRuta {
                vistos += 1
                let tipo = Int32(e.pointee.fts_info)
                switch tipo {
                case FTS_F:
                    let st = e.pointee.fts_statp.pointee
                    let enlaces = max(1, Int64(st.st_nlink))
                    let bloques = Int64(st.st_blocks) * 512 / enlaces
                    guard bloques > 0 else { continue }
                    if (st.st_flags & UInt32(UF_COMPRESSED)) != 0 {
                        totalPrivado += bloques
                    } else if let info = Privado.consultar(e.pointee.fts_path) {
                        let priv = min(info.privado, bloques)
                        totalPrivado += priv
                        let compartido = max(0, bloques - priv)
                        if compartido > 0, info.clon != 0, info.copias >= 2, st.st_nlink == 1 {
                            var g = clonesInternos[info.clon] ?? GrupoClon(copiasTotales: info.copias, inodos: [], tamanoCompartido: 0)
                            g.inodos.insert(st.st_ino)
                            g.tamanoCompartido = max(g.tamanoCompartido, compartido)
                            clonesInternos[info.clon] = g
                        }
                    } else {
                        totalPrivado += bloques
                    }
                case FTS_D, FTS_SL, FTS_SLNONE:
                    totalPrivado += Int64(e.pointee.fts_statp.pointee.st_blocks) * 512
                default:
                    break
                }
            }
        }
        // Si todas las copias de un clon viven dentro de las rutas a borrar, su contenido sí se libera una vez.
        for g in clonesInternos.values where g.copiasTotales >= 2 && g.inodos.count >= Int(g.copiasTotales) {
            totalPrivado += g.tamanoCompartido
        }
        return totalPrivado
    }

    // MARK: - 1. Proyectos: hashes obsoletos en Rust target/{debug,release}/build/<crate>-<hash>

    /// Parsea un nombre de subcarpeta de Cargo `build/` con forma `<crate>-<16 hex chars>` (`[0-9a-f]`).
    private static func parsearCrateRust190(_ nombre: String) -> (crate: String, hash: String)? {
        guard let guion = nombre.lastIndex(of: "-") else { return nil }
        let crate = nombre[..<guion]
        let hash = nombre[nombre.index(after: guion)...]
        guard !crate.isEmpty, hash.count == 16,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        return (String(crate), String(hash))
    }

    /// Detecta hashes obsoletos dentro de `target/debug/build` y `target/release/build` de un proyecto Rust,
    /// conservando siempre la compilación más reciente de cada crate en cada perfil (`debug` y `release` por separado).
    /// Devuelve las rutas obsoletas ordenadas, los bytes privados reales (descontando clones APFS) y el número de crates afectados.
    static func hashesObsoletosRust(en targetDir: String) -> (rutas: [URL], bytesPrivados: Int64, cratesAfectados: Int) {
        guard esCarpetaReal190(targetDir) else { return ([], 0, 0) }
        var obsoletas: [String] = []
        var crates = Set<String>()

        for perfil in ["debug", "release"] {
            let buildDir = targetDir + "/" + perfil + "/build"
            guard esCarpetaReal190(buildDir) else { continue }
            var porCrate: [String: [(ruta: String, nombre: String, mtime: Int)]] = [:]
            for nombre in hijosNombres190(buildDir) {
                guard let parsed = parsearCrateRust190(nombre) else { continue }
                let ruta = buildDir + "/" + nombre
                guard let st = stat190(ruta), (st.st_mode & S_IFMT) == S_IFDIR else { continue }
                let mtime = max(Int(st.st_mtimespec.tv_sec), Fechas.ultimoCambio([ruta]))
                porCrate[parsed.crate, default: []].append((ruta, nombre, mtime))
            }
            for (crate, entradas) in porCrate where entradas.count >= 2 {
                // Ordenar por fecha de modificación más reciente primero; conservar la más reciente.
                let ordenadas = entradas.sorted { a, b in
                    a.mtime != b.mtime ? a.mtime > b.mtime : a.nombre > b.nombre
                }
                crates.insert(crate)
                for vieja in ordenadas.dropFirst() {
                    obsoletas.append(vieja.ruta)
                }
            }
        }
        guard !obsoletas.isEmpty else { return ([], 0, 0) }
        obsoletas.sort()
        let bytesPrivados = bytesPrivadosDeRutas190(obsoletas)
        return (obsoletas.map { URL(fileURLWithPath: $0) }, bytesPrivados, crates.count)
    }

    /// Limpieza selectiva de hashes obsoletos en `target/{debug,release}/build/<crate>-<hash>` de proyectos Rust:
    /// libera gigabytes de compilaciones incrementales antiguas sin destruir la compilación activa.
    func proyectos190GB(_ c: Contexto) -> [Elemento] {
        var targets = Set<String>()
        for a in c.indice.artefactos where Rutas.nombre(a.ruta) == "target" {
            if access(Rutas.padre(a.ruta) + "/Cargo.toml", F_OK) == 0 {
                targets.insert(a.ruta)
            }
        }
        for ruta in c.indice.carpetas.keys where Rutas.nombre(ruta) == "target" {
            if access(Rutas.padre(ruta) + "/Cargo.toml", F_OK) == 0 {
                targets.insert(ruta)
            }
        }

        var r: [Elemento] = []
        for target in targets.sorted() {
            guard Self.esCarpetaReal190(target), Self.enCasaSinEnlaces190(target) else { continue }
            let hallazgo = Self.hashesObsoletosRust(en: target)
            guard !hallazgo.rutas.isEmpty, hallazgo.bytesPrivados >= minimo else { continue }
            let raizProyecto = Rutas.padre(target)
            let nombreProyecto = Rutas.nombre(raizProyecto)
            let tamanos = hallazgo.rutas.map { Self.medida($0.path, c) }
            let ultimo = hallazgo.rutas.compactMap { Self.ultimoCambioDentro($0.path, c) }.max()
            let nCarpetas = hallazgo.rutas.count
            let nCrates = hallazgo.cratesAfectados
            r.append(Elemento(
                nombre: "Hashes obsoletos de Rust en \(nombreProyecto)",
                detalle: "\(Formato.numero(nCarpetas)) \(nCarpetas == 1 ? "carpeta antigua" : "carpetas antiguas") de scripts de compilación (\(Formato.numero(nCrates)) \(nCrates == 1 ? "crate" : "crates")) en \(Formato.rutaCorta(target))/{debug,release}/build (~ \(Formato.bytes(hallazgo.bytesPrivados)) privados reales).",
                consecuencia: "Solo se borran los hashes antiguos de cada crate; la compilación más reciente de cada uno, tus binarios compilados y tu código fuente se conservan intactos, sin tener que recompilar desde cero.",
                rutas: hallazgo.rutas,
                tamanosRutas: tamanos,
                ultimoUso: ultimo,
                categoria: .proyectos,
                riesgo: .seguro,
                seleccionado: true,
                motivos: [
                    .bien("checkmark.shield.fill", "Conserva el build actual",
                          "Para cada crate con varios hashes en target/{debug,release}/build, se conserva intacta la compilación más reciente y solo se eliminan las anteriores."),
                    .bien("arrow.triangle.2.circlepath", "Sin recompilar todo",
                          "Cargo acumula hashes viejos de build-scripts cuando cambian features o dependencias; borrarlos no destruye tu compilación activa."),
                ],
                enUso: .programas(nombre: "Rust / Cargo", ejecutables: ["cargo", "rustc"]),
                dueno: nombreProyecto,
                nivel: .normal,
                cambioAnalizado: ultimo
            ))
        }
        r += salidasBuildLocales190(c)
        return r
    }

    /// Detecta carpetas locales de salidas de compilación de desarrollo (`.openbot-build` y `out-dev-app`) dentro de
    /// proyectos del usuario en `~/Downloads` y `~/Desktop` (`>= 20 MB`, quietas `>= 24 h`). Se ofrecen como opt-in
    /// recuperables en la Papelera (`.revisar`, `nivel: .nunca`).
    private func salidasBuildLocales190(_ c: Contexto) -> [Elemento] {
        let nombresSalida: Set<String> = [".openbot-build", "out-dev-app"]
        let marcadoresProyecto = ["package.json", "Cargo.toml", ".git", "pyproject.toml", "Package.swift", "Makefile"]
        let umbralBytes: Int64 = 20_000_000
        let ahora = Date()

        let raicesBuscadas = [Rutas.enHome("Downloads").path, Rutas.enHome("Desktop").path]
            .filter(Self.esCarpetaReal190)
        guard !raicesBuscadas.isEmpty else { return [] }

        var candidatas = Set<String>()
        for raiz in raicesBuscadas {
            let prefijo = raiz + "/"
            // Proyectos de primer nivel en ~/Downloads y ~/Desktop.
            for proyecto in Self.hijosNombres190(raiz, incluirOcultos: false) {
                let dirProyecto = prefijo + proyecto
                guard Self.esCarpetaReal190(dirProyecto) else { continue }
                for salida in nombresSalida {
                    let ruta = dirProyecto + "/" + salida
                    if Self.esCarpetaReal190(ruta) { candidatas.insert(ruta) }
                }
            }
            // También cualquier subcarpeta indexada con ese nombre dentro de ~/Downloads o ~/Desktop.
            for ruta in c.indice.carpetas.keys where ruta.hasPrefix(prefijo) {
                if nombresSalida.contains(Rutas.nombre(ruta)), Self.esCarpetaReal190(ruta) {
                    candidatas.insert(ruta)
                }
            }
        }

        var porProyecto: [String: [(url: URL, bytes: Int64, cambio: Date)]] = [:]
        for ruta in candidatas.sorted() {
            // Las sesiones pueden mezclar bases de datos y archivos de pruebas.
            // Solo se ofrecen sus intermedios verificados, nunca el contenedor.
            if ruta.hasSuffix("/.openbot-build")
                && (PruebasOpenBot.contienePruebas(ruta) || CacheBun.contieneCache(ruta)
                    || Rutas.existe(ruta + "/rust-next")) { continue }
            guard Self.enCasaSinEnlaces190(ruta),
                  !ruta.contains("/node_modules/"),
                  !ruta.contains("/.git/") else { continue }
            let raizProyecto = Rutas.padre(ruta)
            guard marcadoresProyecto.contains(where: { access(raizProyecto + "/" + $0, F_OK) == 0 }) else { continue }
            let url = URL(fileURLWithPath: ruta)
            guard Seguridad.sePuedeBorrar(url) else { continue }
            let bytes = Self.medida(ruta, c)
            guard bytes >= umbralBytes,
                  let cambio = Self.ultimoCambioDentro(ruta, c),
                  ahora.timeIntervalSince(cambio) >= Self.unDia190 else { continue }
            porProyecto[raizProyecto, default: []].append((url, bytes, cambio))
        }

        var r: [Elemento] = []
        for (raizProyecto, carpetas) in porProyecto.sorted(by: { $0.key < $1.key }) {
            let ordenadas = carpetas.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
            let nombreProyecto = Rutas.nombre(raizProyecto)
            let nombresCarpetas = ordenadas.map(\.url.lastPathComponent)
            let ultimo = ordenadas.map(\.cambio).max()
            let cuando = Formato.haceCuanto(ultimo).lowercased()
            r.append(Elemento(
                nombre: "Salidas de compilación local en \(nombreProyecto) (\(Formato.lista(nombresCarpetas)))",
                detalle: "Carpetas locales de compilación (\(Formato.lista(nombresCarpetas))) dentro de \(Formato.rutaCorta(raizProyecto)), sin cambios desde \(cuando).",
                consecuencia: "Se mueven a la Papelera las salidas locales de compilación (\(Formato.lista(nombresCarpetas))) de \(nombreProyecto). Tu código fuente y tu repositorio git no se tocan; si vuelves a compilar el proyecto, se regeneran.",
                rutas: ordenadas.map(\.url),
                tamanosRutas: ordenadas.map(\.bytes),
                ultimoUso: ultimo,
                categoria: .proyectos,
                riesgo: .revisar,
                seleccionado: false,
                motivos: [
                    .info("shippingbox.fill", "Salidas de compilación local",
                          "Carpetas generadas al compilar en desarrollo (\(Formato.lista(nombresCarpetas))). No se marcan solas: revísalas antes por si conservan capturas o resultados locales que quieras guardar."),
                    .info("moon.zzz.fill", "Sin cambios en 24+ h",
                          "Último cambio \(cuando). Se mueve a la Papelera."),
                ],
                enUso: .proyecto(nombre: nombreProyecto, raiz: raizProyecto),
                dueno: nombreProyecto,
                nivel: .nunca,
                costes: [.recompilacion(proyecto: nombreProyecto), .borraSalidas(proyecto: nombreProyecto)],
                cambioAnalizado: ultimo
            ))
        }
        return r
    }

    // MARK: - 2. Emuladores: SDK de Android residual completo

    /// Detecta `~/Library/Android/sdk` completo cuando ya no existe Android Studio, no hay AVDs y no hay proyectos Gradle/Android.
    /// Separa `platform-tools` (`adb`/`fastboot`) en un segundo elemento opcional por si se usa `adb` por USB.
    func emuladores190GB(_ c: Contexto) -> [Elemento] {
        guard !Self.hayAndroidStudio190(c) else { return [] }
        // Comprobar ausencia de AVDs en ~/.android/avd y en todo el índice.
        guard c.indice.avds.isEmpty else { return [] }
        let avdDir = Rutas.enHome(".android/avd").path
        if Self.hijosNombres190(avdDir).contains(where: { $0.hasSuffix(".avd") || $0.hasSuffix(".ini") }) {
            return []
        }
        // Comprobar ausencia de proyectos Gradle/Android autónomos reales (excluyendo node_modules y submódulos modules/*/android).
        let hayWrapperReal = c.indice.wrappersGradle.contains { !Self.esSubmoduloAndroid190($0) }
        guard !hayWrapperReal, !Self.hayProyectoAndroidGradle190(c) else {
            return []
        }

        let sdk = Rutas.enHome("Library/Android/sdk")
        guard Self.esCarpetaReal190(sdk.path), Self.enCasaSinEnlaces190(sdk.path) else { return [] }

        var r: [Elemento] = []
        let componentes = ["platforms", "build-tools", "cmdline-tools", "sources", "ndk", "cmake"]
        let rutasSDK = componentes.map { sdk.appendingPathComponent($0) }
            .filter { Self.esCarpetaReal190($0.path) }
        let tamanosSDK = rutasSDK.map { Self.medida($0.path, c) }
        let totalSDK = tamanosSDK.reduce(0, +)
        if !rutasSDK.isEmpty, totalSDK >= minimo {
            let nombres = rutasSDK.map(\.lastPathComponent)
            r.append(Elemento(
                nombre: "SDK de Android residual (sin Android Studio ni proyectos)",
                detalle: "Componentes del SDK en ~/Library/Android/sdk (\(Formato.lista(nombres))) sin Android Studio, emuladores ni proyectos Gradle/Android.",
                consecuencia: "Se borran estas componentes del SDK de Android (van a la Papelera). Si vuelves a instalar Android Studio o compilas un proyecto Android, el SDK Manager las descarga de nuevo (necesita internet). platform-tools (adb/fastboot) se ofrece aparte.",
                rutas: rutasSDK,
                tamanosRutas: tamanosSDK,
                ultimoUso: rutasSDK.compactMap { Self.ultimoCambioDentro($0.path, c) }.max(),
                categoria: .emuladores,
                riesgo: .revisar,
                seleccionado: false,
                motivos: [
                    .info("questionmark.folder.fill", "Sin Android Studio ni proyectos",
                          "No se encontró Android Studio instalado, ni emuladores en ~/.android/avd, ni proyectos Android/Gradle autónomos (gradlew o settings.gradle + app/build.gradle) en tus carpetas."),
                    .info("arrow.down.circle.fill", "Se vuelve a descargar",
                          "Si vuelves a desarrollar para Android, el SDK Manager vuelve a descargar estos paquetes."),
                ],
                enUso: .rutas(nombre: "SDK de Android", raiz: sdk.path),
                dueno: "Android Studio",
                nivel: .nunca,
                costes: [.descarga(bytes: totalSDK)]
            ))
        }

        let platformTools = sdk.appendingPathComponent("platform-tools")
        if Self.esCarpetaReal190(platformTools.path) {
            let tamPT = Self.medida(platformTools.path, c)
            if tamPT >= minimo {
                r.append(Elemento(
                    nombre: "Android platform-tools residual (adb y fastboot)",
                    detalle: "Herramientas adb y fastboot en ~/Library/Android/sdk/platform-tools (sin Android Studio, AVDs ni proyectos Gradle).",
                    consecuencia: "Dejarás de tener adb y fastboot en el SDK de Android (va a la Papelera). Si aún conectas teléfonos Android por USB con adb/fastboot, consérvalo.",
                    rutas: [platformTools],
                    tamanosRutas: [tamPT],
                    ultimoUso: Self.ultimoCambioDentro(platformTools.path, c),
                    categoria: .emuladores,
                    riesgo: .revisar,
                    seleccionado: false,
                    motivos: [
                        .info("cable.connector", "Separado por si usas adb por USB",
                              "Aunque Android Studio no está instalado, algunas personas conservan platform-tools para depurar o transferir archivos por USB con adb/fastboot."),
                    ],
                    enUso: .programas(nombre: "adb / fastboot", ejecutables: ["adb", "fastboot"]),
                    dueno: "Android Studio",
                    nivel: .nunca,
                    costes: [.descarga(bytes: tamPT)]
                ))
            }
        }
        return r
    }

    // MARK: - 3. Desarrollo: restos dev/IA y Homebrew avanzado

    func desarrollo190GB(_ c: Contexto) -> [Elemento] {
        var r: [Elemento] = []
        r += agenteAndroidStudioHuerfano190(c)
        r += azureHuerfano190(c)
        r += agyYAntigravityCli190(c)
        r += cachesNodeModulesHuerfanas190(c)
        r += restosHerramientasDesinstaladas190(c)
        r += walYTmpAgentForge190(c)
        r += homebrewAvanzado190(c)
        return r
    }

    /// `~/.android/studio` y `~/.android-studio` cuando Android Studio no está instalado.
    private func agenteAndroidStudioHuerfano190(_ c: Contexto) -> [Elemento] {
        guard !Self.hayAndroidStudio190(c) else { return [] }
        let candidatas = [Rutas.enHome(".android/studio"), Rutas.enHome(".android-studio")]
            .filter { Self.esCarpetaReal190($0.path) && Self.enCasaSinEnlaces190($0.path) }
        guard !candidatas.isEmpty else { return [] }
        let tamanos = candidatas.map { Self.medida($0.path, c) }
        guard tamanos.reduce(0, +) >= minimo else { return [] }
        return [Elemento(
            nombre: "Agente de Android Studio huérfano",
            detalle: "Datos del agente y runtime de Android Studio en \(Formato.lista(candidatas.map { Formato.rutaCorta($0) })) sin Android Studio instalado.",
            consecuencia: "Se borran estas carpetas residuales (van a la Papelera). Si vuelves a instalar Android Studio, las recrea automáticamente.",
            rutas: candidatas,
            tamanosRutas: tamanos,
            ultimoUso: candidatas.compactMap { Self.ultimoCambioDentro($0.path, c) }.max(),
            categoria: .desarrollo,
            riesgo: .revisar,
            seleccionado: false,
            motivos: [.info("puzzlepiece.extension.fill", "Sin Android Studio",
                            "Android Studio no está instalado en este Mac, así que su agente local ya no se utiliza.")],
            enUso: .app(nombre: "Android Studio", claves: ["com.google.android.studio"]),
            dueno: "Android Studio",
            nivel: .nunca
        )]
    }

    /// `~/.azure/bin` (o `~/.azure`) >= 10 MB si no existe `az` ni `bicep` instalado.
    private func azureHuerfano190(_ c: Contexto) -> [Elemento] {
        guard !Self.existeAlgunComando190(["az", "bicep", "azure-cli"], c) else { return [] }
        let azureBin = Rutas.enHome(".azure/bin")
        let azure = Rutas.enHome(".azure")
        let umbral: Int64 = 10_000_000

        if Self.esCarpetaReal190(azureBin.path), Self.enCasaSinEnlaces190(azureBin.path) {
            let tam = Self.medida(azureBin.path, c)
            if tam >= umbral {
                return [Elemento(
                    nombre: "Binarios huérfanos de Azure CLI / Bicep",
                    detalle: "Binarios descargados en ~/.azure/bin (como Bicep) sin los comandos az ni bicep instalados en el sistema.",
                    consecuencia: "Se borran solo los binarios de ~/.azure/bin (van a la Papelera). Si vuelves a instalar Azure CLI, los vuelve a descargar.",
                    rutas: [azureBin],
                    tamanosRutas: [tam],
                    ultimoUso: Self.ultimoCambioDentro(azureBin.path, c),
                    categoria: .desarrollo,
                    riesgo: .revisar,
                    seleccionado: false,
                    motivos: [.info("terminal.fill", "Sin az ni bicep",
                                    "No encontré los comandos az ni bicep instalados en el PATH ni en Homebrew.")],
                    enUso: .rutas(nombre: "Azure CLI", raiz: azureBin.path),
                    dueno: "Azure CLI",
                    nivel: .nunca,
                    costes: [.descarga(bytes: tam)]
                )]
            }
        }
        if Self.esCarpetaReal190(azure.path), Self.enCasaSinEnlaces190(azure.path) {
            let tam = Self.medida(azure.path, c)
            if tam >= umbral {
                return [Elemento(
                    nombre: "Restos de Azure CLI (~/.azure)",
                    detalle: "Carpeta ~/.azure sin los comandos az ni bicep instalados en el sistema.",
                    consecuencia: "Se borra la caché y configuración local de Azure CLI (va a la Papelera). Comprueba que no necesites perfiles guardados antes de limpiarla.",
                    rutas: [azure],
                    tamanosRutas: [tam],
                    ultimoUso: Self.ultimoCambioDentro(azure.path, c),
                    categoria: .desarrollo,
                    riesgo: .revisar,
                    seleccionado: false,
                    motivos: [.info("terminal.fill", "Sin az ni bicep",
                                    "No encontré los comandos az ni bicep instalados en el PATH ni en Homebrew.")],
                    enUso: .rutas(nombre: "Azure CLI", raiz: azure.path),
                    dueno: "Azure CLI",
                    nivel: .nunca
                )]
            }
        }
        return []
    }

    /// Binario `agy` viejo duplicado entre `~/.local/bin/agy` y `~/.gemini/bin/agy`, más `~/.gemini/antigravity-cli` legacy.
    private func agyYAntigravityCli190(_ c: Contexto) -> [Elemento] {
        var r: [Elemento] = []
        let localAgy = Rutas.enHome(".local/bin/agy")
        let geminiAgy = Rutas.enHome(".gemini/bin/agy")
        if let st1 = Self.stat190(localAgy.path), let st2 = Self.stat190(geminiAgy.path),
           (st1.st_mode & S_IFMT) == S_IFREG, (st2.st_mode & S_IFMT) == S_IFREG,
           !(st1.st_dev == st2.st_dev && st1.st_ino == st2.st_ino) {
            let t1 = (st1.st_mtimespec.tv_sec, st1.st_mtimespec.tv_nsec)
            let t2 = (st2.st_mtimespec.tv_sec, st2.st_mtimespec.tv_nsec)
            let activoEnPath = Self.primeroEnPath190("agy", c)
            let seleccion: (viejo: URL, stViejo: stat, nuevo: URL, stNuevo: stat)?
            if t1 < t2 {
                seleccion = (localAgy, st1, geminiAgy, st2)
            } else if t2 < t1 {
                seleccion = (geminiAgy, st2, localAgy, st1)
            } else if let activo = activoEnPath {
                if activo == Rutas.real(localAgy) {
                    seleccion = (geminiAgy, st2, localAgy, st1)
                } else if activo == Rutas.real(geminiAgy) {
                    seleccion = (localAgy, st1, geminiAgy, st2)
                } else {
                    seleccion = nil
                }
            } else {
                seleccion = nil
            }
            if let s = seleccion {
                let bytes = Int64(s.stViejo.st_blocks) * 512
                if bytes >= minimo {
                    let fechaVieja = Date(timeIntervalSince1970: TimeInterval(s.stViejo.st_mtimespec.tv_sec))
                    let fechaNueva = Date(timeIntervalSince1970: TimeInterval(s.stNuevo.st_mtimespec.tv_sec))
                    var motivos: [Motivo] = [
                        .info("doc.on.doc.fill", "Copia más antigua",
                              "Hay otra copia más reciente de agy en \(Formato.rutaCorta(s.nuevo)) (\(Formato.haceCuanto(fechaNueva).lowercased()) frente a \(Formato.haceCuanto(fechaVieja).lowercased()))."),
                    ]
                    if let activo = activoEnPath, activo == Rutas.real(s.viejo) {
                        motivos.append(.aviso("terminal.fill", "Primero en tu PATH",
                                              "Tu PATH apunta primero a esta copia antigua (\(Formato.rutaCorta(s.viejo))). Si la borras, tu terminal pasará a usar la de \(Formato.rutaCorta(s.nuevo)) (comprueba tu PATH)."))
                    }
                    r.append(Elemento(
                        nombre: "Binario agy antiguo duplicado (\(Formato.rutaCorta(s.viejo)))",
                        detalle: "Existen dos copias del binario agy (~/.local/bin/agy y ~/.gemini/bin/agy); esta es la versión anterior.",
                        consecuencia: "Se mueve a la Papelera la copia antigua (\(Formato.rutaCorta(s.viejo))). La copia más reciente en \(Formato.rutaCorta(s.nuevo)) no se toca.",
                        rutas: [s.viejo],
                        tamanosRutas: [bytes],
                        ultimoUso: fechaVieja,
                        categoria: .desarrollo,
                        riesgo: .revisar,
                        seleccionado: false,
                        motivos: motivos,
                        enUso: .rutas(nombre: "agy", raiz: s.viejo.path),
                        dueno: "Antigravity",
                        nivel: .nunca
                    ))
                }
            }
        }

        let cliLegacy = Rutas.enHome(".gemini/antigravity-cli")
        if Self.esCarpetaReal190(cliLegacy.path), Self.enCasaSinEnlaces190(cliLegacy.path) {
            let tam = Self.medida(cliLegacy.path, c)
            if tam >= minimo, let cambio = Self.ultimoCambioDentro(cliLegacy.path, c),
               Date().timeIntervalSince(cambio) >= 14 * Self.unDia190 {
                var motivos: [Motivo] = [
                    .info("clock.arrow.circlepath", "CLI anterior sin actividad",
                          "Lleva sin cambios desde \(Formato.haceCuanto(cambio).lowercased()) (más de 14 días)."),
                ]
                if let cmd = c.apps.comandoDentro(de: cliLegacy.path) {
                    motivos.append(.aviso("terminal.fill", "Enlazado desde PATH",
                                          "El comando «\(cmd)» todavía apunta a esta carpeta: revisa tu PATH antes de borrarla."))
                }
                r.append(Elemento(
                    nombre: "Antigravity CLI legacy (~/.gemini/antigravity-cli)",
                    detalle: "Instalación heredada de antigravity-cli en ~/.gemini/antigravity-cli sin actividad reciente.",
                    consecuencia: "Se mueve a la Papelera esta copia antigua de la CLI. Tu app Antigravity y tus conversaciones no se tocan.",
                    rutas: [cliLegacy],
                    tamanosRutas: [tam],
                    ultimoUso: cambio,
                    categoria: .desarrollo,
                    riesgo: .revisar,
                    seleccionado: false,
                    motivos: motivos,
                    enUso: .rutas(nombre: "antigravity-cli", raiz: cliLegacy.path),
                    dueno: "Antigravity",
                    nivel: .nunca
                ))
            }
        }
        return r
    }

    /// Cachés `<nombre>-node_modules` huérfanas en `~/.cache` cuyo proyecto `<nombre>` ya no existe y llevan >= 7 días quietas.
    private func cachesNodeModulesHuerfanas190(_ c: Contexto) -> [Elemento] {
        let cache = Rutas.enHome(".cache")
        guard Self.esCarpetaReal190(cache.path), Self.enCasaSinEnlaces190(cache.path) else { return [] }
        let basesProyecto = ["", "Downloads", "Desktop", "Documents", "Projects", "Developer"]
            .map { $0.isEmpty ? Rutas.home.path : Rutas.enHome($0).path }
        let sufijo = "-node_modules"
        let ahora = Date()

        var huerfanas: [(url: URL, proyecto: String, bytes: Int64, cambio: Date)] = []
        for nombre in Self.hijosNombres190(cache.path) where nombre.hasSuffix(sufijo) && nombre.count > sufijo.count {
            let dir = cache.appendingPathComponent(nombre)
            guard Self.esCarpetaReal190(dir.path) else { continue }
            let proyecto = String(nombre.dropLast(sufijo.count))
            let proyectoL = proyecto.lowercased()
            let existeProyecto = basesProyecto.contains { base in
                if Rutas.existe(base + "/" + proyecto) { return true }
                return Self.hijosNombres190(base).contains { $0.lowercased() == proyectoL }
            }
            guard !existeProyecto else { continue }
            guard let cambio = Self.ultimoCambioDentro(dir.path, c),
                  ahora.timeIntervalSince(cambio) >= 7 * Self.unDia190 else { continue }
            let bytes = Self.medida(dir.path, c)
            guard bytes > 0 else { continue }
            huerfanas.append((dir, proyecto, bytes, cambio))
        }
        let total = huerfanas.reduce(Int64(0)) { $0 + $1.bytes }
        guard !huerfanas.isEmpty, total >= minimo else { return [] }
        let ultimo = huerfanas.map(\.cambio).max()
        let nombres = huerfanas.map(\.proyecto)
        return [Elemento(
            nombre: huerfanas.count == 1
                ? "Caché huérfana de node_modules: \(nombres[0])"
                : "Cachés huérfanas de node_modules en ~/.cache (\(huerfanas.count))",
            detalle: "Carpetas *-node_modules en ~/.cache (\(Formato.listaCorta(huerfanas.map(\.url.lastPathComponent), maximo: 4))) sin carpeta de proyecto correspondiente en ~, Downloads, Desktop, Documents, Projects ni Developer.",
            consecuencia: "Nada: son cachés de dependencias de proyectos que ya no están y se regeneran automáticamente si vuelven a necesitarse.",
            rutas: huerfanas.map(\.url),
            tamanosRutas: huerfanas.map(\.bytes),
            ultimoUso: ultimo,
            categoria: .desarrollo,
            riesgo: .seguro,
            seleccionado: true,
            motivos: [
                .bien("questionmark.folder.fill", "Proyecto ausente",
                      "No existe ninguna carpeta \(Formato.listaCorta(nombres, maximo: 4)) en tus ubicaciones habituales de trabajo."),
                .bien("moon.zzz.fill", "Sin cambios en 7+ días",
                      "Último cambio \(Formato.haceCuanto(ultimo).lowercased())."),
            ],
            dueno: "Node.js",
            nivel: .normal,
            cambioAnalizado: ultimo
        )]
    }

    /// Restos de herramientas desinstaladas: `~/.config/manicode`, `~/.m2/wrapper`, `com.apple.container/kernels`, `~/Library/Python/<X.Y>`.
    private func restosHerramientasDesinstaladas190(_ c: Contexto) -> [Elemento] {
        var r: [Elemento] = []
        let ahora = Date()

        // 1. ~/.config/manicode si no existe codebuff ni freebuff.
        let manicode = Rutas.enHome(".config/manicode")
        if Self.esCarpetaReal190(manicode.path), Self.enCasaSinEnlaces190(manicode.path),
           !Self.existeAlgunComando190(["codebuff", "freebuff"], c) {
            let tam = Self.medida(manicode.path, c)
            if tam >= minimo {
                r.append(Elemento(
                    nombre: "Restos de Codebuff / Freebuff (~/.config/manicode)",
                    detalle: "Datos y binarios en ~/.config/manicode cuando ni codebuff ni freebuff están instalados en tu PATH.",
                    consecuencia: "Se mueve a la Papelera ~/.config/manicode. Si vuelves a instalar Codebuff o Freebuff, se recrea al iniciar sesión.",
                    rutas: [manicode],
                    tamanosRutas: [tam],
                    ultimoUso: Self.ultimoCambioDentro(manicode.path, c),
                    categoria: .desarrollo,
                    riesgo: .revisar,
                    seleccionado: false,
                    motivos: [.info("terminal.fill", "Comandos no instalados",
                                    "No encontré codebuff ni freebuff en el PATH ni en tus comandos globales.")],
                    enUso: .rutas(nombre: "Codebuff / Freebuff", raiz: manicode.path),
                    dueno: "Codebuff / Freebuff",
                    nivel: .nunca
                ))
            }
        }

        // 2. ~/.m2/wrapper si no hay mvn ni proyectos pom.xml.
        let m2Wrapper = Rutas.enHome(".m2/wrapper")
        if Self.esCarpetaReal190(m2Wrapper.path), Self.enCasaSinEnlaces190(m2Wrapper.path),
           !Self.existeAlgunComando190(["mvn"], c),
           !Self.hayProyectoConArchivo190(["pom.xml"], c) {
            let tam = Self.medida(m2Wrapper.path, c)
            if tam >= minimo {
                r.append(Elemento(
                    nombre: "Distribuciones de Maven Wrapper (~/.m2/wrapper)",
                    detalle: "Versiones de Apache Maven descargadas por mvnw en ~/.m2/wrapper sin Maven instalado ni proyectos pom.xml.",
                    consecuencia: "Si vuelves a compilar un proyecto Maven con ./mvnw, vuelve a descargar la versión que necesite (necesita internet).",
                    rutas: [m2Wrapper],
                    tamanosRutas: [tam],
                    ultimoUso: Self.ultimoCambioDentro(m2Wrapper.path, c),
                    categoria: .desarrollo,
                    riesgo: .revisar,
                    seleccionado: false,
                    motivos: [.info("questionmark.folder.fill", "Sin Maven ni proyectos pom.xml",
                                    "No encontré el comando mvn ni ningún proyecto con pom.xml en tus carpetas.")],
                    enUso: .rutas(nombre: "Maven", raiz: m2Wrapper.path),
                    dueno: "Maven",
                    nivel: .nunca,
                    costes: [.descarga(bytes: tam)]
                ))
            }
        }

        // 3. ~/Library/Application Support/com.apple.container/kernels si containers/ no existe o está vacía.
        let containerBase = Rutas.enHome("Library/Application Support/com.apple.container")
        let kernels = containerBase.appendingPathComponent("kernels")
        let containers = containerBase.appendingPathComponent("containers")
        if Self.esCarpetaReal190(kernels.path), Self.enCasaSinEnlaces190(kernels.path),
           Self.hijosNombres190(containers.path).isEmpty {
            let tam = Self.medida(kernels.path, c)
            if tam >= 10_000_000 {
                r.append(Elemento(
                    nombre: "Kernels de Apple Container sin contenedores",
                    detalle: "Imágenes de kernel Linux en ~/Library/Application Support/com.apple.container/kernels sin ningún contenedor creado.",
                    consecuencia: "Si vuelves a usar Apple Container, vuelve a descargar el kernel necesario (necesita internet).",
                    rutas: [kernels],
                    tamanosRutas: [tam],
                    ultimoUso: Self.ultimoCambioDentro(kernels.path, c),
                    categoria: .desarrollo,
                    riesgo: .revisar,
                    seleccionado: false,
                    motivos: [.info("shippingbox", "Sin contenedores activos",
                                    "La carpeta containers/ no existe o está vacía.")],
                    enUso: .proceso(nombre: "Apple Container", patron: "container-apiserver"),
                    dueno: "Apple Container",
                    nivel: .nunca,
                    costes: [.descarga(bytes: tam)]
                ))
            }
        }

        // 4. ~/Library/Python/<X.Y> sin cambios en >= 60 días (>= 10 MB).
        let pythonBase = Rutas.enHome("Library/Python")
        if Self.esCarpetaReal190(pythonBase.path), Self.enCasaSinEnlaces190(pythonBase.path) {
            for nombre in Self.hijosNombres190(pythonBase.path) where Self.pareceVersionPython190(nombre) {
                let dir = pythonBase.appendingPathComponent(nombre)
                guard Self.esCarpetaReal190(dir.path) else { continue }
                let tam = Self.medida(dir.path, c)
                guard tam >= 10_000_000,
                      let cambio = Self.ultimoCambioDentro(dir.path, c),
                      ahora.timeIntervalSince(cambio) >= 60 * Self.unDia190 else { continue }
                r.append(Elemento(
                    nombre: "Paquetes de usuario de Python \(nombre) inactivos",
                    detalle: "Paquetes instalados con «pip install --user» en ~/Library/Python/\(nombre) sin cambios en más de 60 días.",
                    consecuencia: "Los scripts o comandos que dependan de paquetes instalados para Python \(nombre) dejarán de encontrarlos hasta reinstalarlos con pip. Va a la Papelera.",
                    rutas: [dir],
                    tamanosRutas: [tam],
                    ultimoUso: cambio,
                    categoria: .desarrollo,
                    riesgo: .revisar,
                    seleccionado: false,
                    motivos: [.info("moon.zzz.fill", "Sin cambios en 60+ días",
                                    "Última modificación dentro de ~/Library/Python/\(nombre): \(Formato.haceCuanto(cambio).lowercased()).")],
                    enUso: .rutas(nombre: "Python \(nombre)", raiz: dir.path),
                    dueno: "Python",
                    nivel: .nunca
                ))
            }
        }
        return r
    }

    private static func pareceVersionPython190(_ s: String) -> Bool {
        let partes = s.split(separator: ".", omittingEmptySubsequences: false)
        guard partes.count == 2, !partes[0].isEmpty, !partes[1].isEmpty else { return false }
        return partes[0].allSatisfy(\.isNumber) && partes[1].allSatisfy(\.isNumber)
    }

    /// WAL huérfano en `~/.agentforge/state.sqlite-wal` sobre una base `state.sqlite` de 0 B, y temporales `*.tmp` viejos.
    private func walYTmpAgentForge190(_ c: Contexto) -> [Elemento] {
        let dir = Rutas.enHome(".agentforge")
        guard Self.esCarpetaReal190(dir.path), Self.enCasaSinEnlaces190(dir.path),
              c.procesos.abiertos.hayAbierto(dentroDe: dir.path) == nil else { return [] }
        let ahora = Date()
        var rutas: [URL] = []
        var tamanos: [Int64] = []
        var fechas: [Date] = []

        let db = dir.appendingPathComponent("state.sqlite")
        let wal = dir.appendingPathComponent("state.sqlite-wal")
        let shm = dir.appendingPathComponent("state.sqlite-shm")
        if let stDB = Self.stat190(db.path), (stDB.st_mode & S_IFMT) == S_IFREG, stDB.st_size == 0,
           let stWal = Self.stat190(wal.path), (stWal.st_mode & S_IFMT) == S_IFREG, stWal.st_blocks > 0 {
            rutas.append(wal)
            tamanos.append(Int64(stWal.st_blocks) * 512)
            fechas.append(Date(timeIntervalSince1970: TimeInterval(stWal.st_mtimespec.tv_sec)))
            if let stShm = Self.stat190(shm.path), (stShm.st_mode & S_IFMT) == S_IFREG {
                rutas.append(shm)
                tamanos.append(Int64(stShm.st_blocks) * 512)
                fechas.append(Date(timeIntervalSince1970: TimeInterval(stShm.st_mtimespec.tv_sec)))
            }
        }
        for n in Self.hijosNombres190(dir.path, incluirOcultos: true) where n.hasSuffix(".tmp") {
            let u = dir.appendingPathComponent(n)
            guard let st = Self.stat190(u.path), (st.st_mode & S_IFMT) == S_IFREG else { continue }
            let fecha = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            guard ahora.timeIntervalSince(fecha) >= Self.unDia190 else { continue }
            rutas.append(u)
            tamanos.append(Int64(st.st_blocks) * 512)
            fechas.append(fecha)
        }
        let total = tamanos.reduce(0, +)
        guard !rutas.isEmpty, total >= minimo else { return [] }
        return [Elemento(
            nombre: "WAL y temporales huérfanos de AgentForge",
            detalle: "Diario WAL (state.sqlite-wal sobre state.sqlite de 0 B) y archivos .tmp antiguos en ~/.agentforge.",
            consecuencia: "Se mueven a la Papelera estos archivos huérfanos. Tu configuración y otros datos de AgentForge no se tocan.",
            rutas: rutas,
            tamanosRutas: tamanos,
            ultimoUso: fechas.max(),
            categoria: .desarrollo,
            riesgo: .revisar,
            seleccionado: false,
            motivos: [.info("cylinder.split.1x2.fill", "WAL sobre base vacía",
                            "state.sqlite ocupa 0 B mientras su diario -wal o temporales .tmp siguen reteniendo espacio en disco.")],
            enUso: .rutas(nombre: "AgentForge", raiz: dir.path),
            dueno: "AgentForge",
            nivel: .nunca
        )]
    }

    /// Homebrew avanzado: `.git` no-shallow (`>= 50 MB`), `var/postgresql@*` vacío y parado (`>= 14 días`),
    /// `var/cache` regenerable y casks huérfanos en formato moderno Homebrew 7+ (`Casks/<cask>.json`).
    private func homebrewAvanzado190(_ c: Contexto) -> [Elemento] {
        var r: [Elemento] = []
        let usoBrew = EnUso.proceso(nombre: "Homebrew", patron: "/library/homebrew/brew.")
        let brewActivo = c.procesos.quienUsa(usoBrew) != nil
        let postgresActivo = c.procesos.quienUsa(.proceso(nombre: "PostgreSQL", patron: "postgres")) != nil
        let libre = InfoDisco.libreAhora()
        let hayGit = FileManager.default.isExecutableFile(atPath: "/usr/bin/git")
        let hayTrash = FileManager.default.isExecutableFile(atPath: "/usr/bin/trash")
        let ahora = Date()

        func elementoCompactarGitHomebrew(repo: String, gitDir: String, nombreRepo: String, tamGit: Int64) -> Elemento {
            let cuenta = HistorialGit.cuenta(repo)
            let sueltos = (cuenta["size"] ?? 0) * 1024
            let tamPack = (cuenta["size-pack"] ?? 0) * 1024
            let packs = cuenta["packs"] ?? 0
            let necesario = sueltos + tamPack + 1_000_000_000
            let estimado = min(tamGit, max(sueltos / 2 + (packs > 1 ? tamPack / 3 : tamPack / 5), minimo))
            let ultimoGitSeg = Fechas.ultimoCambio([gitDir])
            let ultimoGit = ultimoGitSeg > 0 ? Date(timeIntervalSince1970: TimeInterval(ultimoGitSeg)) : nil
            var motivos: [Motivo] = [
                .bien("archivebox.fill", "Sin borrar nada",
                      "Solo reempaqueta el historial de git de \(nombreRepo) (git gc sin podar): no borra commits, ramas ni fórmulas, y no necesita internet ni contraseña."),
            ]
            if libre < necesario {
                motivos.append(.aviso("externaldrive.badge.exclamationmark", "Falta espacio",
                                      "Para compactarlo hacen falta unos \(Formato.bytes(necesario)) libres y ahora hay \(Formato.bytes(libre)). Si sigue así al limpiar, no lo empezaré."))
            }
            return Elemento(
                nombre: "Compactar historial git de \(nombreRepo)",
                detalle: "El repositorio git de \(nombreRepo) en \(Formato.rutaCorta(gitDir)) ocupa \(Formato.bytes(tamGit)) (\(packs) \(packs == 1 ? "pack" : "packs")\(sueltos > 0 ? ", \(Formato.bytes(sueltos)) sueltos" : "")).",
                consecuencia: "Ejecuta «git gc» sin podar nada (acción segura de compactación): tus fórmulas, casks y el historial de Homebrew quedan intactos, y se calcula un ahorro de unos \(Formato.bytes(estimado)). Gasta un rato de procesador.",
                rutas: [URL(fileURLWithPath: gitDir)],
                tamanoFijo: estimado,
                ultimoUso: ultimoGit,
                categoria: .desarrollo,
                riesgo: .seguro,
                seleccionado: true,
                accion: .compactarGit(repo: repo),
                motivos: motivos,
                enUso: usoBrew,
                dueno: "Homebrew",
                nivel: .maximo,
                costes: [.tiempoCPU]
            )
        }

        for prefijo in Rutas.homebrew {
            let brew = prefijo + "/bin/brew"

            // (a) <prefijo>/.git (>= 80 MB: compactarGit seguro sin pérdida; 50–80 MB: shallow/gc opt-in) y Taps/*/*/.git (>= 50 MB).
            let gitDir = prefijo + "/.git"
            if Self.esCarpetaPropia190(gitDir), hayGit,
               !Rutas.existe(gitDir + "/index.lock"), !Rutas.existe(gitDir + "/gc.pid") {
                let tamGit = Tamanos.recorriendo(gitDir)
                if tamGit >= 80_000_000, !brewActivo {
                    r.append(elementoCompactarGitHomebrew(repo: prefijo, gitDir: gitDir, nombreRepo: "Homebrew", tamGit: tamGit))
                } else if tamGit >= 50_000_000 {
                    let esShallow = Rutas.existe(gitDir + "/shallow")
                    let ultimoGitSeg = Fechas.ultimoCambio([gitDir])
                    let ultimoGit = ultimoGitSeg > 0 ? Date(timeIntervalSince1970: TimeInterval(ultimoGitSeg)) : nil
                    if esShallow && !brewActivo {
                        r.append(elementoCompactarGitHomebrew(repo: prefijo, gitDir: gitDir, nombreRepo: "Homebrew", tamGit: tamGit))
                    } else if !esShallow {
                        r.append(Elemento(
                            nombre: "Historial git completo de Homebrew (\(Formato.rutaCorta(gitDir)))",
                            detalle: "El repositorio principal de Homebrew en \(Formato.rutaCorta(gitDir)) conserva todo su historial git (\(Formato.bytes(tamGit))) sin modo shallow.",
                            consecuencia: "Ejecuta «git -C \(prefijo) fetch --depth=1» (necesita internet) para convertirlo a historial shallow sin romper Homebrew. En el siguiente «git gc --prune=now» o «brew update» se reducirán unos 150 MB.",
                            rutas: [URL(fileURLWithPath: gitDir)],
                            tamanoFijo: tamGit,
                            ultimoUso: ultimoGit,
                            categoria: .desarrollo,
                            riesgo: .revisar,
                            seleccionado: false,
                            accion: .comando(programa: "/usr/bin/git",
                                             argumentos: ["-C", prefijo, "fetch", "--depth=1"],
                                             entorno: ["GIT_TERMINAL_PROMPT": "0"],
                                             limite: 180),
                            motivos: [
                                .info("arrow.triangle.branch", "Repositorio no-shallow",
                                      "No existe .git/shallow en \(Formato.rutaCorta(prefijo)). Convertirlo a depth=1 permite que el siguiente git gc o brew update recorte ~150 MB de historial."),
                            ],
                            enUso: usoBrew,
                            dueno: "Homebrew",
                            nivel: .nunca
                        ))
                    }
                }
            }

            let tapsDir = prefijo + "/Library/Taps"
            if !brewActivo, hayGit, Self.esCarpetaReal190(tapsDir) {
                for org in Self.hijosNombres190(tapsDir) {
                    let orgDir = tapsDir + "/" + org
                    guard Self.esCarpetaReal190(orgDir) else { continue }
                    for tap in Self.hijosNombres190(orgDir) {
                        let tapRepo = orgDir + "/" + tap
                        let tapGit = tapRepo + "/.git"
                        guard Self.esCarpetaPropia190(tapGit),
                              !Rutas.existe(tapGit + "/index.lock"), !Rutas.existe(tapGit + "/gc.pid") else { continue }
                        let tamTapGit = Tamanos.recorriendo(tapGit)
                        guard tamTapGit >= 50_000_000 else { continue }
                        let cuenta = HistorialGit.cuenta(tapRepo)
                        let sueltos = (cuenta["size"] ?? 0) * 1024
                        let packs = cuenta["packs"] ?? 0
                        guard sueltos >= 10_000_000 || packs >= 2 || tamTapGit >= 80_000_000 else { continue }
                        r.append(elementoCompactarGitHomebrew(repo: tapRepo, gitDir: tapGit,
                                                              nombreRepo: "tap \(org)/\(tap)", tamGit: tamTapGit))
                    }
                }
            }

            // (b) <prefijo>/var/postgresql* parado, sin postgres activo, sin bases de usuario (base/ solo {"1","4","5"}),
            //     tamaño por defecto <= 60 MB y >= 14 días sin cambios. Siempre recuperable vía Papelera cuando sea posible.
            let varDir = prefijo + "/var"
            if Self.esCarpetaReal190(varDir) {
                if !postgresActivo {
                    for nombre in Self.hijosNombres190(varDir) where nombre.hasPrefix("postgresql") {
                        let pgDir = varDir + "/" + nombre
                        guard Self.esCarpetaPropia190(pgDir),
                              !Rutas.existe(pgDir + "/postmaster.pid"),
                              Self.tipo190(pgDir + "/PG_VERSION") == S_IFREG,
                              Self.esCarpetaReal190(pgDir + "/base"),
                              c.procesos.usando(pgDir) == nil else { continue }
                        let baseHijos = Self.hijosNombres190(pgDir + "/base")
                        let numericos = baseHijos.filter { !$0.isEmpty && $0.allSatisfy(\.isNumber) && Self.esCarpetaReal190(pgDir + "/base/" + $0) }
                        let otrosNoTmp = baseHijos.filter { $0 != "pgsql_tmp" && !($0.allSatisfy(\.isNumber)) }
                        let porDefecto: Set<String> = ["1", "4", "5"]
                        guard !numericos.isEmpty, Set(numericos).isSubset(of: porDefecto), otrosNoTmp.isEmpty else { continue }
                        let ultimoSeg = Fechas.ultimoCambio([pgDir])
                        guard ultimoSeg > 0 else { continue }
                        let ultimoFecha = Date(timeIntervalSince1970: TimeInterval(ultimoSeg))
                        guard ahora.timeIntervalSince(ultimoFecha) >= 14 * Self.unDia190 else { continue }
                        let tam = Tamanos.recorriendo(pgDir)
                        // Un clúster recién inicializado con initdb ocupa ~35-50 MB; > 60 MB puede contener tablas en la base postgres por defecto.
                        guard tam >= minimo, tam <= 60_000_000 else { continue }
                        let url = URL(fileURLWithPath: pgDir)
                        let borrableDirecto = Seguridad.sePuedeBorrar(url)
                        let accionPG: AccionLimpieza
                        let consecuenciaPG: String
                        if borrableDirecto {
                            accionPG = .borrar
                            consecuenciaPG = "Se mueve a la Papelera este clúster vacío de PostgreSQL. Si vuelves a iniciar \(nombre), ejecuta «initdb» para crear un clúster nuevo."
                        } else if hayTrash {
                            accionPG = .comando(programa: "/usr/bin/trash", argumentos: [pgDir], entorno: [:], limite: 120)
                            consecuenciaPG = "Se mueve a la Papelera con «/usr/bin/trash» este clúster vacío de PostgreSQL (sin contraseña y recuperable). No contiene bases de datos de usuario; si vuelves a usarlo, «initdb» lo recrea."
                        } else {
                            accionPG = .comando(programa: "/bin/rm", argumentos: ["-rf", pgDir], entorno: [:], limite: 120)
                            consecuenciaPG = "Se elimina este clúster vacío de PostgreSQL con «rm -rf \(pgDir)» (no pasa por la Papelera). No contiene bases de datos de usuario; si vuelves a usarlo, «initdb» lo recrea."
                        }
                        r.append(Elemento(
                            nombre: "Clúster vacío de \(nombre) (Homebrew)",
                            detalle: "Carpeta de datos de PostgreSQL en \(Formato.rutaCorta(pgDir)) (\(Formato.bytes(tam))), parada (sin postmaster.pid ni procesos postgres activos) y solo con las 3 bases vacías por defecto (template1, template0, postgres).",
                            consecuencia: consecuenciaPG,
                            rutas: [url],
                            tamanosRutas: borrableDirecto ? [tam] : [],
                            tamanoFijo: borrableDirecto ? nil : tam,
                            ultimoUso: ultimoFecha,
                            categoria: .desarrollo,
                            riesgo: .revisar,
                            seleccionado: false,
                            accion: accionPG,
                            motivos: [
                                .info("cylinder.split.1x2.fill", "Sin bases de datos propias",
                                      "En base/ solo están las 3 bases de sistema por defecto (OIDs \(numericos.sorted().joined(separator: ", "))) y ocupa \(Formato.bytes(tam)) (tamaño por defecto de initdb): cero bases creadas por ti."),
                                .info("moon.zzz.fill", "Parado desde \(Formato.haceCuanto(ultimoFecha).lowercased())",
                                      "No existe postmaster.pid, no hay ningún proceso postgres en marcha y lleva más de 14 días sin cambios."),
                            ],
                            enUso: .proceso(nombre: "PostgreSQL", patron: "postgres"),
                            dueno: "PostgreSQL",
                            nivel: .nunca
                        ))
                    }
                }

                // (c) <prefijo>/var/cache (caché de fontconfig regenerable).
                let varCache = varDir + "/cache"
                if Self.esCarpetaPropia190(varCache) {
                    let tam = Tamanos.recorriendo(varCache)
                    if tam >= minimo {
                        let url = URL(fileURLWithPath: varCache)
                        let ultimoSeg = Fechas.ultimoCambio([varCache])
                        let ultimoFecha = ultimoSeg > 0 ? Date(timeIntervalSince1970: TimeInterval(ultimoSeg)) : nil
                        let borrableDirecto = Seguridad.sePuedeBorrar(url)
                        r.append(Elemento(
                            nombre: "Caché de Homebrew (\(Formato.rutaCorta(varCache)))",
                            detalle: "Caché local de Homebrew en \(Formato.rutaCorta(varCache)) (principalmente índices de fuentes de fontconfig).",
                            consecuencia: "Nada: fontconfig y las fórmulas de Homebrew regeneran esta caché automáticamente la próxima vez que la necesiten.",
                            rutas: [url],
                            tamanosRutas: borrableDirecto ? [tam] : [],
                            tamanoFijo: borrableDirecto ? nil : tam,
                            ultimoUso: ultimoFecha,
                            categoria: .desarrollo,
                            riesgo: .seguro,
                            seleccionado: true,
                            accion: borrableDirecto
                                ? .borrar
                                : .comando(programa: "/usr/bin/find",
                                           argumentos: [varCache, "-mindepth", "1", "-delete"],
                                           entorno: [:],
                                           limite: 120),
                            motivos: [.bien("arrow.triangle.2.circlepath", "Caché regenerable",
                                            "Caché temporal de fuentes y herramientas de Homebrew (fontconfig): se reconstruye sola.")],
                            enUso: usoBrew,
                            dueno: "Homebrew",
                            nivel: .normal
                        ))
                    }
                }
            }

            // (d) Casks huérfanos en formato moderno Homebrew 7+ (Casks/<cask>.json sin INSTALL_RECEIPT.json).
            let caskroom = prefijo + "/Caskroom"
            if Self.esCarpetaPropia190(caskroom), FileManager.default.isExecutableFile(atPath: brew) {
                for cask in Self.hijosNombres190(caskroom) {
                    let caskDir = caskroom + "/" + cask
                    guard Self.esCarpetaPropia190(caskDir),
                          // Si tiene recibo antiguo válido, ya lo ofrece `casksSinApp` en Escaner+Android.swift.
                          !Self.caskSoloConApp(caskDir),
                          Self.tieneMetadataCaskModerno190(caskDir: caskDir, cask: cask),
                          let appRota = Self.symlinkAppRotoEnCask190(caskDir) else { continue }
                    // Si hay otra app instalada con ese nombre en este Mac, puede haberse movido a mano.
                    let baseApp = (appRota.nombre as NSString).deletingPathExtension
                    guard c.apps.nombreApp(para: baseApp) == nil else { continue }
                    let tam = Tamanos.recorriendo(caskDir)
                    r.append(Elemento(
                        nombre: "Cask huérfano de Homebrew: \(cask)",
                        detalle: "El cask \(cask) en \(Formato.rutaCorta(caskDir)) tiene un enlace roto hacia \(appRota.destino) (ya no existe) y metadatos modernos de Homebrew (Casks/\(cask).json).",
                        consecuencia: "Ejecuta «brew uninstall --cask --force \(cask)» para limpiar su registro huérfano en Caskroom. Si la app volviera a estar instalada al limpiar, LimpiadorMac se detiene antes de ejecutarlo. No pasa por la Papelera.",
                        rutas: [URL(fileURLWithPath: caskDir)],
                        tamanoFijo: tam,
                        categoria: .desarrollo,
                        riesgo: .revisar,
                        seleccionado: false,
                        accion: .comando(programa: brew,
                                         argumentos: ["uninstall", "--cask", "--force", cask],
                                         entorno: Self.entornoDeBrew,
                                         limite: 120),
                        motivos: [
                            .info("app.dashed", "Enlace .app roto",
                                  "En Caskroom solo queda un enlace simbólico roto a \(appRota.destino) y no encontré \(baseApp) instalada."),
                            .info("shippingbox.fill", "Formato Homebrew moderno",
                                  "Detectado mediante sus metadatos Casks/\(cask).json en .metadata."),
                        ],
                        enUso: usoBrew,
                        dueno: "Homebrew",
                        nivel: .nunca,
                        siempreVisible: true
                    ))
                }
            }
        }
        return r
    }

    /// Comprueba si `<caskDir>/.metadata` contiene un manifiesto moderno `Casks/<cask>.json` (hasta 3 niveles).
    private static func tieneMetadataCaskModerno190(caskDir: String, cask: String) -> Bool {
        let meta = caskDir + "/.metadata"
        guard esCarpetaReal190(meta) else { return false }
        let objetivo = cask + ".json"
        if tipo190(meta + "/Casks/" + objetivo) == S_IFREG { return true }
        for v in hijosNombres190(meta) {
            let vDir = meta + "/" + v
            guard esCarpetaReal190(vDir) else { continue }
            if tipo190(vDir + "/Casks/" + objetivo) == S_IFREG { return true }
            for ts in hijosNombres190(vDir) {
                let tsDir = vDir + "/" + ts
                guard esCarpetaReal190(tsDir) else { continue }
                if tipo190(tsDir + "/Casks/" + objetivo) == S_IFREG { return true }
            }
        }
        return false
    }

    /// Busca un symlink `.app` roto dentro de las versiones de `<caskDir>` apuntando a `/Applications/...` o `~/Applications/...`.
    private static func symlinkAppRotoEnCask190(_ caskDir: String) -> (nombre: String, destino: String)? {
        let versiones = hijosNombres190(caskDir).filter { esCarpetaReal190(caskDir + "/" + $0) }
        guard !versiones.isEmpty else { return nil }
        let appsEnCasa = Rutas.enHome("Applications").path + "/"
        let appsEnCasaReal = Rutas.real(Rutas.enHome("Applications")) + "/"
        var encontrado: (String, String)?
        for v in versiones {
            let vDir = caskDir + "/" + v
            for h in hijosNombres190(vDir) where h.hasSuffix(".app") {
                let ruta = vDir + "/" + h
                guard tipo190(ruta) == S_IFLNK else { return nil }
                // Si el destino existe, el cask NO es huérfano.
                guard !FileManager.default.fileExists(atPath: ruta),
                      let destino = try? FileManager.default.destinationOfSymbolicLink(atPath: ruta),
                      !destino.hasPrefix("/Volumes/"),
                      destino.hasPrefix("/Applications/") || destino.hasPrefix(appsEnCasa) || destino.hasPrefix(appsEnCasaReal) else {
                    return nil
                }
                encontrado = (h, destino)
            }
        }
        return encontrado
    }

    // MARK: - 4. Cachés de aplicaciones: Aerials thumbnails y Zoom Custom3DAvatarElementV2

    func caches190GB(_ c: Contexto) -> [Elemento] {
        var r: [Elemento] = []
        let ahora = Date()

        // 1. ~/Library/Application Support/com.apple.wallpaper/aerials/thumbnails (>= 5 MB, >= 7 días sin cambios).
        let thumbs = Rutas.enHome("Library/Application Support/com.apple.wallpaper/aerials/thumbnails")
        if Self.esCarpetaReal190(thumbs.path), Self.enCasaSinEnlaces190(thumbs.path) {
            let tam = Self.medida(thumbs.path, c)
            if tam >= 5_000_000,
               let cambio = Self.ultimoCambioDentro(thumbs.path, c),
               ahora.timeIntervalSince(cambio) >= 7 * Self.unDia190 {
                r.append(Elemento(
                    nombre: "Miniaturas de fondos de pantalla (Aerials)",
                    detalle: "Miniaturas en caché de los fondos y salvapantallas en movimiento de macOS en ~/Library/Application Support/com.apple.wallpaper/aerials/thumbnails.",
                    consecuencia: "macOS vuelve a descargar o generar estas miniaturas cuando abras Ajustes del Sistema › Fondo de pantalla. Tus fondos y vídeos actuales no se tocan.",
                    rutas: [thumbs],
                    tamanosRutas: [tam],
                    ultimoUso: cambio,
                    categoria: .cachesApps,
                    riesgo: .seguro,
                    seleccionado: true,
                    motivos: [
                        .bien("photo.on.rectangle.angled", "Caché de miniaturas",
                              "Son solo vistas previas de la galería de fondos aéreos; macOS las regenera bajo demanda."),
                        .bien("moon.zzz.fill", "Sin cambios en 7+ días",
                              "Última actividad: \(Formato.haceCuanto(cambio).lowercased()). Entra en «Liberar al máximo»."),
                    ],
                    dueno: "macOS",
                    nivel: .maximo,
                    costes: [.descarga(bytes: tam)],
                    cambioAnalizado: cambio
                ))
            }
        }

        // Nota: Custom3DAvatarElementV2 de Zoom ya lo detecta `Escaner+Terceros.swift` («Piezas de avatares 3D de Zoom»).
        return r
    }

    // MARK: - 5. Sistema: temporales de CommandCode en /tmp (descontando clones APFS)

    func sistema190GB(_ c: Contexto) -> [Elemento] {
        var r: [Elemento] = []
        let ahora = Date()
        let uid = getuid()

        // 1. /private/tmp/commandcode-<uid>: subcarpetas inactivas >= 2 h sin archivos abiertos,
        //    sin duplicar lo que ya emite `sesionesDeAgentes` (>= 24 h) y midiendo bytes privados reales (clones APFS).
        let ccRaiz = Rutas.tmp + "/commandcode-\(uid)"
        if Self.esCarpetaPropia190(ccRaiz) {
            let casa = Rutas.real(Rutas.home)
            let yaEnSesiones = Set(c.indice.sesionesDeAgentes)
            let ccActivo = c.procesos.programas.contains {
                let n = $0.nombre
                return n.contains("commandcode") || $0.ruta.lowercased().contains("command-code")
            } || c.procesos.lineas.contains {
                $0.contains("command-code") || $0.contains("commandcode")
            }

            // Recoger subcarpetas candidatas (scratchpad, sesiones directas o de proyecto `-...`).
            var candidatas: [String] = []
            for h in Self.hijosNombres190(ccRaiz, incluirOcultos: false) {
                let p = ccRaiz + "/" + h
                guard Self.esCarpetaPropia190(p) else { continue }
                if h.hasPrefix("-") {
                    let subHijos = Self.hijosNombres190(p, incluirOcultos: false)
                        .map { p + "/" + $0 }
                        .filter { Self.esCarpetaPropia190($0) }
                    if subHijos.isEmpty { candidatas.append(p) } else { candidatas += subHijos }
                } else {
                    candidatas.append(p)
                }
            }

            for ruta in candidatas {
                // Nunca tocar la casa de prueba en tests.
                guard casa != ruta, !casa.hasPrefix(ruta + "/"), !ruta.hasPrefix(casa + "/") else { continue }
                guard c.procesos.abiertos.hayAbierto(dentroDe: ruta) == nil else { continue }
                let ultimo = Self.ultimoCambioDentro(ruta, c)
                let horas = ultimo.map { ahora.timeIntervalSince($0) / 3600 } ?? .infinity
                guard horas >= 2 else { continue }
                // Si ya aparece en `c.indice.sesionesDeAgentes` y tiene >= 24 h, `sesionesDeAgentes(c)` ya la emite.
                if yaEnSesiones.contains(ruta) && horas >= 24 { continue }
                let bytesPrivados = Self.bytesPrivadosDeRutas190([ruta])
                guard bytesPrivados >= minimo else { continue }
                let esNormal = horas >= 24 && !ccActivo
                let esMaximo = !ccActivo && horas >= 2
                let nombreSub = Rutas.nombre(ruta)
                let cuando = Formato.haceCuanto(ultimo).lowercased()
                let url = URL(fileURLWithPath: ruta)
                guard Seguridad.sePuedeBorrar(url) else { continue }
                let tamReportado = c.indice.info(ruta) != nil ? Self.medida(ruta, c) : bytesPrivados
                let motivo: Motivo
                if esNormal {
                    motivo = .bien("moon.zzz.fill", "Inactiva 24+ h",
                                   "Sin cambios desde \(cuando), sin archivos abiertos y sin procesos de CommandCode activos.")
                } else if esMaximo {
                    motivo = .info("clock.fill", "Inactiva 2+ h",
                                   "Sin cambios desde \(cuando), sin archivos abiertos y sin procesos de CommandCode activos. Lo marco cuando lleve 24 h sin cambios; «Liberar al máximo» ya lo incluye, porque lleva más de 2 h sin cambios y nada lo usa.")
                } else {
                    motivo = .info("clock.fill", ccActivo ? "CommandCode en marcha" : "Sesión reciente",
                                   "Último cambio \(cuando). Revísala antes de borrarla por si conserva borradores de una sesión reciente.")
                }
                r.append(Elemento(
                    nombre: "Temporales de CommandCode (\(nombreSub))",
                    detalle: "Subcarpeta temporal de CommandCode en \(Formato.rutaCorta(ruta)) con \(Formato.bytes(bytesPrivados)) privados reales (descontando clones APFS).",
                    consecuencia: "Se borra esta carpeta temporal de CommandCode; tus proyectos no se tocan.",
                    rutas: [url],
                    tamanosRutas: [tamReportado],
                    ultimoUso: ultimo,
                    categoria: .sistema,
                    riesgo: esMaximo ? .seguro : .revisar,
                    // `Evaluador` fija `marcable = seleccionado && riesgo == .seguro` y `Escaner.ejecutar` desmarca
                    // automáticamente `nivel != .normal`, igual que en `Escaner.sistema` (línea 3423): así el modo normal
                    // solo marca `esNormal` y «Liberar al máximo» incluye también 2–24 h sin cambios con CommandCode cerrado.
                    seleccionado: esMaximo,
                    motivos: [motivo],
                    enUso: .carpetaTemporal(nombre: "CommandCode", raiz: ruta),
                    dueno: "CommandCode",
                    nivel: esNormal ? .normal : (esMaximo ? .maximo : .nunca),
                    cambioAnalizado: ultimo
                ))
            }
        }

        // 2. /private/var/tmp/com.apple.CoreSimulator.SimDevice.* propios (>= 24 h) sin Xcode.app:
        //    solo se emiten si `Seguridad.sePuedeBorrar` acepta la ruta (evitando rutas que `generar()` descartaría).
        if !Rutas.casaDePrueba, !Self.existeApp190("Xcode.app"), !c.apps.bundleIDs.contains("com.apple.dt.xcode") {
            let varTmp = "/private/var/tmp"
            for n in Self.hijosNombres190(varTmp) where n.hasPrefix("com.apple.CoreSimulator.SimDevice.") {
                let ruta = varTmp + "/" + n
                guard let st = Self.stat190(ruta), st.st_uid == uid else { continue }
                let tipo = st.st_mode & S_IFMT
                guard tipo == S_IFDIR || tipo == S_IFREG else { continue }
                let url = URL(fileURLWithPath: ruta)
                guard Seguridad.sePuedeBorrar(url) else { continue }
                let cambioSeg = tipo == S_IFDIR ? max(Int(st.st_mtimespec.tv_sec), Fechas.ultimoCambio([ruta])) : Int(st.st_mtimespec.tv_sec)
                let cambio = Date(timeIntervalSince1970: TimeInterval(cambioSeg))
                guard ahora.timeIntervalSince(cambio) >= Self.unDia190 else { continue }
                let tam = tipo == S_IFDIR ? Tamanos.recorriendo(ruta) : Int64(st.st_blocks) * 512
                guard tam >= minimo else { continue }
                r.append(Elemento(
                    nombre: "Temporal de CoreSimulator sin Xcode (\(n))",
                    detalle: "Temporal residual de simulador iOS en \(ruta) sin Xcode instalado.",
                    consecuencia: "Nada: Xcode no está instalado y lleva más de 24 h sin cambios.",
                    rutas: [url],
                    tamanosRutas: [tam],
                    ultimoUso: cambio,
                    categoria: .sistema,
                    riesgo: .seguro,
                    seleccionado: true,
                    motivos: [.bien("moon.zzz.fill", "Sin Xcode y quieto 24+ h",
                                    "No tienes Xcode.app instalada y este temporal lleva sin cambios desde \(Formato.haceCuanto(cambio).lowercased()).")],
                    enUso: .carpetaTemporal(nombre: "CoreSimulator", raiz: ruta),
                    dueno: "CoreSimulator",
                    nivel: .normal,
                    cambioAnalizado: cambio
                ))
            }
        }
        return r
    }

    // MARK: - 6. Restos: variante antigua `Antigravity IDE`

    func restos190GB(_ c: Contexto) -> [Elemento] {
        let dir = Rutas.enHome("Library/Application Support/Antigravity IDE")
        guard Self.esCarpetaReal190(dir.path), Self.enCasaSinEnlaces190(dir.path) else { return [] }
        let tam = Self.medida(dir.path, c)
        guard tam >= 5_000_000 else { return [] }

        let hayAntigravity = Self.existeApp190("Antigravity.app")
            || c.apps.bundleIDs.contains("com.google.antigravity")
        guard hayAntigravity else { return [] }

        let hayIDE = Self.existeApp190("Antigravity IDE.app")
            || c.apps.bundleIDs.contains { $0.contains("antigravityide") || $0.contains("antigravity-ide") || $0.contains("antigravity.ide") }
        let procesoIDE = c.procesos.apps.contains { $0.nombre.lowercased() == "antigravity ide" }
            || c.procesos.programas.contains { $0.ruta.lowercased().contains("antigravity ide") }
            || c.procesos.lineas.contains { $0.contains("antigravity ide") }
        guard !hayIDE, !procesoIDE else { return [] }

        return [Elemento(
            nombre: "Antigravity IDE (variante antigua)",
            detalle: "Datos residuales de la variante anterior en ~/Library/Application Support/Antigravity IDE; tu instalación actual de Antigravity usa ~/Library/Application Support/Antigravity.",
            consecuencia: "Se mueve a la Papelera la carpeta de la variante antigua Antigravity IDE. Tu instalación actual de Antigravity y sus datos en Application Support/Antigravity no se tocan.",
            rutas: [dir],
            tamanosRutas: [tam],
            ultimoUso: Self.ultimoCambioDentro(dir.path, c),
            categoria: .restos,
            riesgo: .revisar,
            seleccionado: false,
            motivos: [.info("puzzlepiece.extension.fill", "Variante sustituida",
                            "Antigravity.app está instalada (y usa Application Support/Antigravity), mientras que Antigravity IDE.app no está instalada ni en ejecución.")],
            enUso: .rutas(nombre: "Antigravity IDE", raiz: dir.path),
            dueno: "Antigravity IDE",
            nivel: .nunca
        )]
    }

    // MARK: - 7. Compresibles APFS LZFSE adicionales (sin solapar con Escaner.swift)

    /// Conservar una compilación no obliga a guardar sus objetos sin comprimir.
    /// Solo en árboles locales de Cargo identificados, nunca en la raíz del proyecto
    /// ni en ejecutables finales, paquetes firmados o archivos sin extensión.
    static func intermediosCargo190(_ targets: Set<String>) -> [String] {
        var carpetas = Set<String>()
        for target in targets where Rutas.nombre(target) == "target" {
            guard target.hasPrefix(Rutas.home.path + "/"), enCasaSinEnlaces190(target),
                  esCarpetaPropia190(target),
                  tipo190(Rutas.padre(target) + "/Cargo.toml") == S_IFREG,
                  tipo190(target + "/.rustc_info.json") == S_IFREG || tipo190(target + "/CACHEDIR.TAG") == S_IFREG
            else { continue }
            let relativa = target.dropFirst(Rutas.home.path.count + 1).split(separator: "/")
            // Excluye dependencias anidadas y las raíces cubiertas por las reglas de runtimes.
            guard relativa.first != "Library", relativa.first != "Applications",
                  !relativa.dropLast().contains(where: {
                      $0.hasPrefix(".") || $0.hasSuffix(".app") || $0 == "node_modules" || $0 == "target"
                  }) else { continue }
            for perfil in ["debug", "release"] {
                let base = target + "/" + perfil
                guard esCarpetaPropia190(base) else { continue }
                for tipo in ["deps", "build", "incremental"] {
                    let raiz = base + "/" + tipo
                    guard esCarpetaPropia190(raiz), enCasaSinEnlaces190(raiz),
                          Seguridad.sePuedeModificar(URL(fileURLWithPath: raiz)) else { continue }
                    carpetas.insert(raiz)
                }
            }
        }
        return carpetas.sorted()
    }

    static let tiposObjetoCargo190: Set<String> = ["rlib", "rmeta", "o", "a", "bc", "wasm", "bin"]

    /// Solo las tres salidas estables de una sesión incremental finalizada por rustc.
    /// El marcador RSIC evita incluir un binario arbitrario que tenga el mismo nombre.
    static func cacheIncrementalRust(_ ruta: String, en raiz: String) -> Bool {
        guard raiz.hasSuffix("/incremental"), ruta.hasPrefix(raiz + "/") else { return false }
        let partes = ruta.dropFirst(raiz.count + 1).split(separator: "/")
        guard partes.count == 3, partes[0].contains("-"), partes[1].hasPrefix("s-"),
              !partes[1].hasSuffix("-working"),
              ["dep-graph.bin", "query-cache.bin", "work-products.bin"].contains(String(partes[2])) else { return false }
        let fd = open(ruta, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var cabecera = [UInt8](repeating: 0, count: 4)
        return pread(fd, &cabecera, 4, 0) == 4 && cabecera == Array("RSIC".utf8)
    }

    func compresibles190GB(_ c: Contexto) -> [Elemento] {
        struct Grupo190 {
            let nombre: String
            let que: String
            let dueno: String
            let compresion: Compresion
            let enUso: EnUso?
            let ignorarAbiertos: Bool
            let nivel: NivelMarcado
        }
        let casa = { (rel: String) in Rutas.enHome(rel).path }
        let targets = Set(c.indice.artefactos.filter { $0.tipo == .cargo }.map(\.ruta))
        let rust = EnUso.programas(nombre: "Rust / Cargo", ejecutables: ["cargo", "rustc", "rustup", "rust-analyzer", "rustdoc", "clippy-driver"])
        // Nota: `.azure/bin`, `.local/{runtime,bin,share/uv/python,share/cursor-agent,share/fnm/node-versions}`,
        // `/opt/homebrew/{Cellar,Caskroom}` y `Library/Group Containers/UBF8T346G9.Office/SolutionPackages` ya los cubre
        // `Escaner.compresibles` (Escaner.swift:6290-6309); aquí se añaden solo raíces estáticas disjuntas (`uid` propio)
        // y nunca se tocan contenedores de Apple (`group.com.apple.*`).
        let grupos: [Grupo190] = [
            Grupo190(
                nombre: "Comprimir objetos de compilación de Rust",
                que: "Objetos y cachés incrementales de Cargo sin cambios durante dos horas. Se excluyen los archivos que el lote vaya a retirar",
                dueno: "Rust / Cargo",
                compresion: Compresion(raices: Self.intermediosCargo190(targets), minDias: Self.esperaProyecto / 86_400,
                                       extensiones: Self.tiposObjetoCargo190),
                enUso: rust,
                ignorarAbiertos: false,
                nivel: .maximo
            ),
            Grupo190(
                nombre: "Comprimir fuentes descargadas por Cargo",
                que: "Fuentes estáticas del registro de paquetes de Rust sin cambios durante al menos un día",
                dueno: "Rust / Cargo",
                compresion: Compresion(raices: [casa(".cargo/registry/src")], minDias: 1,
                                       extensiones: ["rs", "h", "c", "hpp", "cpp", "cc", "wasm"]),
                enUso: rust,
                ignorarAbiertos: false,
                nivel: .maximo
            ),
            Grupo190(
                nombre: "Comprimir bibliotecas descargadas de Gradle",
                que: "Bibliotecas JAR de las distribuciones de Gradle sin cambios durante al menos un día",
                dueno: "Gradle",
                compresion: Compresion(raices: [casa(".gradle/wrapper/dists")], minDias: 1,
                                       extensiones: ["jar"], mirarPaquetes: true),
                enUso: .gradle,
                ignorarAbiertos: false,
                nivel: .maximo
            ),
            Grupo190(
                nombre: "Comprimir binarios de Antigravity/Gemini",
                que: "Binarios de Antigravity y Gemini (~/.gemini/bin, ~/.gemini/antigravity/bin y ~/.gemini/antigravity-cli) sin cambios en las últimas 12 horas",
                dueno: "Antigravity",
                compresion: Compresion(raices: [casa(".gemini/bin"), casa(".gemini/antigravity/bin"),
                                                casa(".gemini/antigravity-cli")],
                                       minDias: 0.5, ignorarCtime: true),
                enUso: nil,
                ignorarAbiertos: false,
                nivel: .maximo
            ),
            Grupo190(
                nombre: "Comprimir Codex Computer Use",
                que: "Componentes de Codex Computer Use (~/.codex/computer-use, incluyendo apps auxiliares internas) sin cambios en las últimas 12 horas",
                dueno: "Codex",
                compresion: Compresion(raices: [casa(".codex/computer-use")],
                                       minDias: 0.5, ignorarCtime: true, permitirAppsInternas: true),
                enUso: .app(nombre: "ChatGPT", claves: ["com.openai.codex", "com.openai.chat", "codex"]),
                ignorarAbiertos: true,
                nivel: .maximo
            ),
            Grupo190(
                nombre: "Comprimir extensiones y herramientas locales",
                que: "Extensiones, herramientas locales y repositorio Maven (~/.antigravity-ide/extensions, ~/.commandcode/projects, ~/Library/Python, ~/.cargo/bin, ~/.local/share/uv/tools, ~/.local/pipx/venvs y ~/.m2/repository) sin cambios en 1 día o más",
                dueno: "Herramientas",
                compresion: Compresion(raices: [casa(".antigravity-ide/extensions"), casa(".commandcode/projects"),
                                                casa("Library/Python"), casa(".cargo/bin"),
                                                casa(".local/share/uv/tools"), casa(".local/pipx/venvs"),
                                                casa(".m2/repository")],
                                       minDias: 1, ignorarCtime: true, mirarPaquetes: true),
                enUso: nil,
                ignorarAbiertos: false,
                nivel: .maximo
            ),
            Grupo190(
                nombre: "Comprimir librerías internas de Homebrew",
                que: "Código fuente y librerías internas de Homebrew (Library/Homebrew) sin cambios en 1 día o más",
                dueno: "Homebrew",
                compresion: Compresion(raices: Rutas.homebrew.map { $0 + "/Library/Homebrew" },
                                       minDias: 1, ignorarCtime: true),
                enUso: .proceso(nombre: "Homebrew", patron: "/library/homebrew/brew."),
                ignorarAbiertos: false,
                nivel: .maximo
            ),
            Grupo190(
                nombre: "Comprimir CLI de OpenCode Desktop",
                que: "Binarios CLI de OpenCode Desktop (~/Library/Application Support/ai.opencode.desktop/cli) sin cambios en 1 día o más",
                dueno: "OpenCode",
                compresion: Compresion(raices: [casa("Library/Application Support/ai.opencode.desktop/cli")],
                                       minDias: 1, ignorarCtime: true),
                enUso: .app(nombre: "OpenCode", claves: ["ai.opencode.desktop", "OpenCode"]),
                ignorarAbiertos: true,
                nivel: .maximo
            ),
            Grupo190(
                nombre: "Comprimir recursos estáticos de apps (Brave, ChatGPT, Container, ZCode, Zoom)",
                que: "Recursos estáticos descargados por Brave (screen_ai, tor, WidevineCdm, CertificateRevocation), ChatGPT (latex), Apple Container (kernels), ZCode y Zoom (data) sin cambios en 1 día o más",
                dueno: "Aplicaciones",
                compresion: Compresion(raices: [casa("Library/Application Support/BraveSoftware/Brave-Browser/screen_ai"),
                                                casa("Library/Application Support/BraveSoftware/Brave-Browser/tor"),
                                                casa("Library/Application Support/BraveSoftware/Brave-Browser/WidevineCdm"),
                                                casa("Library/Application Support/BraveSoftware/Brave-Browser/CertificateRevocation"),
                                                casa("Library/Application Support/ChatGPT/latex"),
                                                casa("Library/Application Support/com.apple.container/kernels"),
                                                casa("Library/Application Support/ZCode"),
                                                casa("Library/Application Support/zoom.us/data")],
                                       minDias: 1, ignorarCtime: true),
                enUso: nil,
                ignorarAbiertos: false,
                nivel: .maximo
            ),
        ]

        let compresiones: [Compresion] = grupos.map { g in
            let validas = g.compresion.raices.filter {
                Self.esCarpetaPropia190($0)
                    && (Self.enCasaSinEnlaces190($0) || Seguridad.esHomebrewPropio(Rutas.real(URL(fileURLWithPath: $0))))
                    && Seguridad.sePuedeModificar(URL(fileURLWithPath: $0), apps: g.compresion.apps)
            }
            return Compresion(raices: validas,
                              minDias: g.compresion.minDias,
                              extensiones: g.compresion.extensiones,
                              apps: g.compresion.apps,
                              ignorarCtime: g.compresion.ignorarCtime,
                              mirarPaquetes: g.compresion.mirarPaquetes,
                              permitirAppsInternas: g.compresion.permitirAppsInternas)
        }

        final class Caja: @unchecked Sendable { var busquedas: [Int: Compresor.Busqueda] = [:] }
        let caja = Caja()
        let candado = NSLock()
        let abiertos = c.procesos.abiertos
        let ignorarLista = grupos.map(\.ignorarAbiertos)
        DispatchQueue.concurrentPerform(iterations: compresiones.count) { i in
            let comp = compresiones[i]
            let b = comp.raices.isEmpty
                ? Compresor.Busqueda()
                : Compresor.buscar(comp, abiertos: abiertos, ignorarAbiertos: ignorarLista[i])
            candado.lock()
            caja.busquedas[i] = b
            candado.unlock()
        }

        var r: [Elemento] = []
        for (i, g) in grupos.enumerated() {
            guard let b = caja.busquedas[i], !b.candidatos.isEmpty,
                  b.ahorro >= Self.ahorroMinimoCompresion190 else { continue }
            r.append(Elemento(
                nombre: g.nombre,
                detalle: "\(g.que): \(Formato.numero(b.candidatos.count)) \(b.candidatos.count == 1 ? "archivo" : "archivos") que ocupan \(Formato.bytes(b.ocupan)).",
                consecuencia: "No se borra nada: ocupan menos y se leen igual gracias a la compresión transparente LZFSE de APFS. Si un programa vuelve a escribir en uno, macOS lo descomprime solo. Comprimir gasta un rato de procesador y lo puedes detener cuando quieras.",
                rutas: compresiones[i].raices.map { URL(fileURLWithPath: $0) },
                tamanoFijo: b.ahorro,
                ultimoUso: b.masReciente,
                categoria: .comprimir,
                riesgo: .seguro,
                seleccionado: true,
                accion: .comprimir(compresiones[i]),
                motivos: Self.motivosCompresion190(b, dias: g.compresion.minDias),
                enUso: g.enUso,
                dueno: g.dueno,
                nivel: g.nivel,
                costes: [.tiempoCPU],
                prevision: PrevisionCompresion(b.candidatos.map { .init(ruta: $0.ruta, ahorro: $0.ahorro, estado: $0.estado) }, ocupan: b.ocupan)
            ))
        }
        return r
    }

    /// Motivos explicativos para elementos de compresión transparente LZFSE (equivalente local de `motivosDeCompresion`).
    private static func motivosCompresion190(_ b: Compresor.Busqueda, dias minDias: Double) -> [Motivo] {
        let dias = max(1, Int(minDias.rounded()))
        var motivos: [Motivo] = [
            .bien("rectangle.compress.vertical", "Sin borrar nada",
                  "Se guardan con la compresión transparente LZFSE de APFS (DECMPFS Tipo 12): el contenido no cambia y se leen igual. Cada archivo se comprueba byte a byte a través del kernel antes de sustituir al original."),
            .info("gauge.with.dots.needle.33percent", "Ahorro estimado",
                  "Comprimí una muestra LZFSE de cada archivo: de los \(Formato.bytes(b.ocupan)) que ocupan \(Formato.numero(b.candidatos.count)) archivos se ahorran unos \(Formato.bytes(b.ahorro))."),
        ]
        var quedan: [String] = []
        func n(_ x: Int, _ uno: String, _ varios: String) -> String { "\(Formato.numero(x)) \(x == 1 ? uno : varios)" }
        if b.recientes > 0 {
            let ventana = minDias < 1 ? "\(max(1, Int(minDias * 24))) h" : (dias == 1 ? "un día" : "\(dias) días")
            quedan.append(n(b.recientes, "con cambios", "con cambios") + " de hace menos de \(ventana)")
        }
        if b.abiertos > 0 { quedan.append(n(b.abiertos, "abierto ahora o en marcha", "abiertos ahora o en marcha")) }
        if b.grandes > 0 {
            quedan.append(n(b.grandes, "de más de 4 GiB", "de más de 4 GiB") + " (\(Formato.bytes(b.bytesGrandes)))")
        }
        if b.compartidos > 0 {
            quedan.append(n(b.compartidos, "que comparte espacio con una copia", "que comparten espacio con una copia") + " (clones o enlaces duros)")
        }
        if b.noRentan > 0 { quedan.append(n(b.noRentan, "que casi no ahorra nada", "que casi no ahorran nada")) }
        if b.yaComprimidos > 0 {
            quedan.append(n(b.yaComprimidos, "que ya estaba comprimido", "que ya estaban comprimidos") + " (\(Formato.bytes(b.bytesYaComprimidos)))")
        }
        if !quedan.isEmpty {
            motivos.append(.info("hand.raised.fill", "Se quedan como están", "No toco \(Formato.lista(quedan))."))
        }
        return motivos
    }

    // MARK: - 8. Duplicados APFS: intra-app en apps propias y cross-zone seguros

    func duplicados190GB(_ c: Contexto) -> [Elemento] {
        duplicadosIntraApp190(c) + duplicadosCrossZone190(c)
    }

    private struct CandidatoArchivo190: Sendable {
        let ruta: String
        let estado: Compresor.EstadoArchivo
        var comprimido: Bool { (estado.banderas & UInt32(UF_COMPRESSED)) != 0 }
    }

    /// Comprueba si un archivo dentro de una app pertenece a metadatos críticos de firma/bundle que nunca se tocan.
    private static func esMetadatoProtegidoDeApp190(_ rutaRelativa: String) -> Bool {
        if rutaRelativa == "Contents/Info.plist" || rutaRelativa == "Contents/PkgInfo" { return true }
        if rutaRelativa.hasPrefix("Contents/_CodeSignature/") || rutaRelativa.hasPrefix("Contents/_MASReceipt/") { return true }
        if rutaRelativa.contains("/_CodeSignature/") || rutaRelativa.contains("/_MASReceipt/") { return true }
        let nombre = Rutas.nombre(rutaRelativa)
        if nombre == "Info.plist" || nombre == "PkgInfo" || nombre == "CodeResources" || nombre == "embedded.provisionprofile" {
            return true
        }
        return false
    }

    /// Carpetas mutables de perfiles, cachés en vivo, sesiones y bases de datos que nunca se deduplican en escaneos cross-zone.
    private static let directoriosMutablesCrossZone190: Set<String> = [
        "Cache", "Cache_Data", "Code Cache", "GPUCache", "GPUPersistentCache",
        "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache", "GraphiteDawnCache", "ShaderCache", "GrShaderCache",
        "Local Storage", "Session Storage", "IndexedDB", "WebStorage", "Service Worker",
        "Shared Dictionary", "File System", "blob_storage", "databases", "Storage",
        "Cookies", "Network", "Crashpad", "Safe Browsing",
        "Sync Data", "Sync Extension Settings", "Local Extension Settings", "Sync App Settings", "Managed Extension Settings",
        "sessions", "archived_sessions", "sqlite", "ipc", "project-metadata-locks", "thread-writer-locks",
        "attachments", "generated_images", "dictation-history", "logs", "Logs", "tmp",
    ]

    /// Extensiones de archivos mutables (bases de datos, diarios, candados, registros) que nunca se deduplican en cross-zone.
    private static let extensionesMutablesCrossZone190: Set<String> = [
        "sqlite", "sqlite3", "sqlitedb", "db", "db3", "duckdb", "realm",
        "ldb", "sst", "mdb", "wal", "shm", "journal", "log", "jsonl",
        "lock", "pid", "sock", "pma", "vscdb", "leveldb", "cookies", "plist",
    ]

    /// Nombres exactos de archivos de estado/perfil mutable (Chromium/Electron/Codex) que se saltan en cross-zone.
    private static let nombresMutablesCrossZone190: Set<String> = [
        "Preferences", "Local State", "History", "Bookmarks", "Cookies", "Login Data",
        "Web Data", "Favicons", "Top Sites", "Shortcuts", "Trust Tokens", "DIPS",
        "Network Persistent State", "TransportSecurity", "Secure Preferences",
    ]

    /// Recorre una carpeta (sin seguir enlaces) recogiendo archivos regulares >= 64 KiB (`minimoDuplicado190`).
    private static func recolectarArchivosRegulares190(en raiz: String, exigirDuenoPropio: Bool,
                                                       excluirMetadatosApp: Bool,
                                                       exigirModificable: Bool, apps: Bool = false,
                                                       excluirMutables: Bool = false,
                                                       rutasExcluidas: Set<String> = [],
                                                       maximo: Int = 200_000) -> [CandidatoArchivo190] {
        guard let rutaC = strdup(raiz) else { return [] }
        defer { free(rutaC) }
        var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
        guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return [] }
        defer { fts_close(fts) }
        let uid = getuid()
        let baseNorm = raiz.hasSuffix("/") ? String(raiz.dropLast()) : raiz
        let prefijo = baseNorm + "/"
        var excluidasNorm = Set<String>()
        for ex in rutasExcluidas {
            let limpia = ex.hasSuffix("/") ? String(ex.dropLast()) : ex
            excluidasNorm.insert(limpia)
            excluidasNorm.insert(Rutas.real(URL(fileURLWithPath: limpia)))
        }
        var r: [CandidatoArchivo190] = []
        var vistos = 0
        while let e = fts_read(fts), vistos < maximo {
            vistos += 1
            let tipo = Int32(e.pointee.fts_info)
            if tipo == FTS_D {
                if e.pointee.fts_level > 0 {
                    let nombre = String(cString: e.pointee.fts_path + (Int(e.pointee.fts_pathlen) - Int(e.pointee.fts_namelen)))
                    if nombre == ".git" || nombre == "_CodeSignature" || nombre == "_MASReceipt"
                        || nombre.hasPrefix(Compresor.prefijoTemporal)
                        || (excluirMutables && directoriosMutablesCrossZone190.contains(nombre)) {
                        fts_set(fts, e, FTS_SKIP)
                        continue
                    }
                    if !excluidasNorm.isEmpty {
                        let rutaDir = String(cString: e.pointee.fts_path)
                        if excluidasNorm.contains(rutaDir) {
                            fts_set(fts, e, FTS_SKIP)
                            continue
                        }
                    }
                }
                continue
            }
            guard tipo == FTS_F else { continue }
            let st = e.pointee.fts_statp.pointee
            guard Int64(st.st_size) >= minimoDuplicado190,
                  st.st_nlink == 1,
                  (st.st_mode & S_IRUSR) != 0,
                  (st.st_flags & Clonador.banderasProhibidas) == 0 else { continue }
            if exigirDuenoPropio && st.st_uid != uid { continue }
            let ruta = String(cString: e.pointee.fts_path)
            if excluirMutables {
                let nombreArchivo = Rutas.nombre(ruta)
                let ext = (nombreArchivo as NSString).pathExtension.lowercased()
                if nombresMutablesCrossZone190.contains(nombreArchivo)
                    || (!ext.isEmpty && extensionesMutablesCrossZone190.contains(ext)) {
                    continue
                }
            }
            if excluirMetadatosApp, ruta.hasPrefix(prefijo) {
                let rel = String(ruta.dropFirst(prefijo.count))
                if esMetadatoProtegidoDeApp190(rel) { continue }
            }
            guard !tieneResourceFork190(ruta) else { continue }
            if exigirModificable {
                guard Seguridad.sePuedeModificar(URL(fileURLWithPath: ruta), apps: apps) else { continue }
                let padre = Rutas.padre(ruta)
                var stPadre = stat()
                let padreOk = access(padre, W_OK) == 0
                    || (lstat(padre, &stPadre) == 0 && (stPadre.st_mode & S_IFMT) == S_IFDIR
                        && stPadre.st_uid == uid && (stPadre.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE)) == 0)
                guard padreOk else { continue }
            }
            r.append(CandidatoArchivo190(ruta: ruta, estado: Compresor.EstadoArchivo(st)))
        }
        return r
    }

    /// Cuenta cuántos clones de cada `cloneID` (>= 64 KiB) viven dentro del `code_sign_clone` transitorio de una app.
    private static func contarClonesEnFirma190(en clonFirma: String, maximo: Int = 100_000) -> [UInt64: Int] {
        guard let rutaC = strdup(clonFirma) else { return [:] }
        defer { free(rutaC) }
        var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
        guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return [:] }
        defer { fts_close(fts) }
        var conteo: [UInt64: Int] = [:]
        var vistos = 0
        while let e = fts_read(fts), vistos < maximo {
            vistos += 1
            guard Int32(e.pointee.fts_info) == FTS_F else { continue }
            let st = e.pointee.fts_statp.pointee
            guard Int64(st.st_size) >= minimoDuplicado190,
                  (st.st_flags & UInt32(UF_COMPRESSED)) == 0,
                  let info = Privado.consultar(e.pointee.fts_path),
                  info.clon != 0 else { continue }
            conteo[info.clon, default: 0] += 1
        }
        return conteo
    }

    /// Deduplicación APFS intra-app en `AppsPropias.candidatas()` (por ejemplo `Brave Browser.app` con frameworks repetidos).
    private func duplicadosIntraApp190(_ c: Contexto) -> [Elemento] {
        let candidatas = AppsPropias.candidatas().filter { app in
            c.procesos.actualizadorEnMarcha(id: app.id.lowercased(), ruta: app.ruta) == nil
        }
        guard !candidatas.isEmpty else { return [] }

        final class Caja: @unchecked Sendable { var resultados: [Int: Elemento] = [:] }
        let caja = Caja()
        let candado = NSLock()

        DispatchQueue.concurrentPerform(iterations: candidatas.count) { i in
            let app = candidatas[i]
            guard let el = Self.analizarDuplicadosEnApp190(app) else { return }
            candado.lock()
            caja.resultados[i] = el
            candado.unlock()
        }

        return candidatas.indices.compactMap { caja.resultados[$0] }
    }

    private static func analizarDuplicadosEnApp190(_ app: AppsPropias.App) -> Elemento? {
        let archivos = recolectarArchivosRegulares190(en: app.ruta, exigirDuenoPropio: true,
                                                      excluirMetadatosApp: true, exigirModificable: true, apps: true)
        guard archivos.count >= 2 else { return nil }

        // 1. Agrupar por tamaño exacto.
        var porTamano: [Int64: [CandidatoArchivo190]] = [:]
        for a in archivos { porTamano[a.estado.tamano, default: []].append(a) }
        var mismosTamanos: [CandidatoArchivo190] = []
        for (_, grupo) in porTamano where grupo.count >= 2 {
            var inodosVistos = Set<String>()
            let unicos = grupo.filter { inodosVistos.insert("\($0.estado.dispositivo):\($0.estado.inodo)").inserted }
            if unicos.count >= 2 { mismosTamanos += unicos }
        }
        guard !mismosTamanos.isEmpty else { return nil }

        // 2. Filtrar por huella parcial (primeros + últimos 64 KiB; cubre el archivo entero hasta 128 KiB).
        var porParcial: [String: [CandidatoArchivo190]] = [:]
        for a in mismosTamanos {
            if let h = Huella.parcial(URL(fileURLWithPath: a.ruta), tamano: a.estado.tamano) {
                porParcial["\(a.estado.tamano):\(h)", default: []].append(a)
            }
        }
        let gruposParcial = porParcial.filter { $0.value.count >= 2 }
        guard !gruposParcial.isEmpty else { return nil }

        // 3. Verificar igualdad completa con SHA-256 para > 128 KiB (para <= 128 KiB, Huella.parcial ya es SHA-256 completo).
        var porHash: [String: [CandidatoArchivo190]] = [:]
        for (claveParcial, grupo) in gruposParcial {
            if grupo[0].estado.tamano <= limiteHuellaCompleta190 {
                porHash[claveParcial] = grupo
            } else {
                for a in grupo {
                    if let h = Huella.sha256(URL(fileURLWithPath: a.ruta)) {
                        porHash["\(a.estado.tamano):\(h)", default: []].append(a)
                    }
                }
            }
        }
        let gruposIguales = porHash.values.filter { $0.count >= 2 }
        guard !gruposIguales.isEmpty else { return nil }

        // Cargar clones del code_sign_clone transitorio de la app de forma perezosa solo si aparece algún clon externo.
        var clonesFirmaCargados = false
        var clonesEnFirma: [UInt64: Int] = [:]
        func obtenerClonesFirma() -> [UInt64: Int] {
            if !clonesFirmaCargados {
                clonesFirmaCargados = true
                if let rutaFirma = Rutas.clonDeFirma(paraBundleID: app.id) {
                    clonesEnFirma = contarClonesEnFirma190(en: rutaFirma)
                }
            }
            return clonesEnFirma
        }

        struct Miembro {
            let archivo: CandidatoArchivo190
            let info: Privado.Info
            var claveClon: String { info.clon != 0 ? "c\(info.clon)" : "i\(archivo.estado.inodo)" }
        }

        var clonaciones: [Clonacion] = []
        var rutasCopias: [URL] = []
        var piezas: [PrevisionCompresion.Archivo] = []
        var ahorroTotal: Int64 = 0
        var ocupanTotal: Int64 = 0
        var ultimo: Date?

        for grupo in gruposIguales {
            let miembros: [Miembro] = grupo.compactMap { a in
                guard let info = Privado.consultar(a.ruta) else { return nil }
                return Miembro(archivo: a, info: info)
            }
            guard let disco = miembros.first?.archivo.estado.dispositivo else { continue }
            let delDisco = miembros.filter { $0.archivo.estado.dispositivo == disco }
            guard delDisco.count >= 2 else { continue }

            let porClon = Dictionary(grouping: delDisco, by: \.claveClon)
                .mapValues { $0.sorted { $0.archivo.ruta < $1.archivo.ruta } }
            guard porClon.count >= 2 else { continue }

            // Elegir original: preferir ya comprimido (menor ocupa), luego un grupo que ya comparta clones (p. ej. con
            // code_sign_clone) o tenga más copias dentro, para que las copias reemplazadas liberen bloques al instante.
            let fuente: Miembro = delDisco.filter(\.archivo.comprimido).min { $0.archivo.estado.ocupa < $1.archivo.estado.ocupa }
                ?? porClon.values.max { a, b in
                    let aCompartido = a[0].info.copias > 1 ? 1 : 0
                    let bCompartido = b[0].info.copias > 1 ? 1 : 0
                    if aCompartido != bCompartido { return aCompartido < bCompartido }
                    if a.count != b.count { return a.count < b.count }
                    return a[0].archivo.ruta > b[0].archivo.ruta
                }![0]

            var copiasGrupo: [(m: Miembro, ahorro: Int64)] = []
            for (clave, subgrupo) in porClon where clave != fuente.claveClon {
                let primero = subgrupo[0]
                if primero.archivo.comprimido {
                    // Un comprimido puede ser el único visible y tener clones fuera de la app.
                    if Int(primero.info.copias) == subgrupo.count {
                        for (idx, m) in subgrupo.enumerated() {
                            copiasGrupo.append((m, idx == 0 ? m.archivo.estado.ocupa : 0))
                        }
                    }
                } else if subgrupo.count == 1 && primero.info.copias <= 1 {
                    let ahorro = min(primero.info.privado, primero.archivo.estado.ocupa)
                    if ahorro > 0 { copiasGrupo.append((primero, ahorro)) }
                } else if Int(primero.info.copias) == subgrupo.count {
                    // Todas las copias de este cloneID están dentro del grupo: se libera una vez al unirlas todas.
                    for (idx, m) in subgrupo.enumerated() {
                        copiasGrupo.append((m, idx == 0 ? m.archivo.estado.ocupa : 0))
                    }
                } else if primero.info.clon != 0 {
                    // Permitir cuando los únicos clones externos viven en el code_sign_clone transitorio de la app.
                    let enFirma = obtenerClonesFirma()[primero.info.clon] ?? 0
                    if enFirma > 0 && Int(primero.info.copias) == subgrupo.count + enFirma {
                        for (idx, m) in subgrupo.enumerated() {
                            copiasGrupo.append((m, idx == 0 ? m.archivo.estado.ocupa : 0))
                        }
                    }
                }
            }
            let ahorroGrupo = copiasGrupo.reduce(Int64(0)) { $0 + $1.ahorro }
            guard !copiasGrupo.isEmpty, ahorroGrupo > 0 else { continue }

            func aArchivo(_ m: Miembro) -> Clonacion.Archivo {
                Clonacion.Archivo(ruta: m.archivo.ruta, tamano: m.archivo.estado.tamano, modificado: m.archivo.estado.modificado)
            }
            clonaciones.append(Clonacion(original: aArchivo(fuente),
                                         copias: copiasGrupo.map { aArchivo($0.m) },
                                         apps: true))
            for (m, ahorro) in copiasGrupo {
                rutasCopias.append(URL(fileURLWithPath: m.archivo.ruta))
                piezas.append(.init(ruta: m.archivo.ruta, ahorro: ahorro))
                ocupanTotal += m.archivo.estado.ocupa
                let fecha = Date(timeIntervalSince1970: TimeInterval(m.archivo.estado.modificado.s))
                ultimo = ultimo.map { max($0, fecha) } ?? fecha
            }
            ahorroTotal += ahorroGrupo
        }

        guard let primera = clonaciones.first, ahorroTotal >= ahorroMinimoIntraApp190 else { return nil }
        let clonacion = Clonacion(original: primera.original,
                                  copias: primera.copias,
                                  otros: Array(clonaciones.dropFirst()),
                                  apps: true)
        let nCopias = rutasCopias.count
        return Elemento(
            nombre: "Unir archivos duplicados dentro de \(app.nombre)",
            detalle: "\(app.nombre)\(app.version.map { " \($0)" } ?? "") contiene \(Formato.numero(nCopias)) \(nCopias == 1 ? "copia repetida" : "copias repetidas") idénticas byte a byte (\(clonaciones.count) \(clonaciones.count == 1 ? "grupo" : "grupos") en \(Formato.rutaCorta(app.ruta))).",
            consecuencia: "No se borra nada ni cambia ninguna ruta: cada archivo sigue en su sitio con sus permisos, fechas y firma válida (se comprueba antes y después), pero el disco guarda el contenido una sola vez mediante clones APFS y ahorras unos \(Formato.bytes(ahorroTotal)). Solo se aplica con \(app.nombre) cerrada; al actualizarse la app puede volver a traer copias separadas.",
            rutas: rutasCopias,
            tamanoFijo: ahorroTotal,
            ultimoUso: ultimo,
            categoria: .duplicados,
            riesgo: .seguro,
            seleccionado: true,
            accion: .clonar(clonacion),
            motivos: [
                .bien("square.on.square", "Sin borrar nada",
                      "Sustituye copias idénticas dentro de \(app.nombre) por clones APFS compartiendo los mismos bloques en disco."),
                .bien("checkmark.seal.fill", "Idénticas y firma válida",
                      "Comprobadas con SHA-256 y revalidadas byte a byte al clonar. La firma de código de \(app.nombre) se verifica antes y después."),
                .info("arrow.triangle.2.circlepath", "Al actualizarse",
                      "Una actualización de \(app.nombre) puede volver a instalar copias independientes; entra solo en «Liberar al máximo»."),
            ],
            enUso: .appInstalada(nombre: app.nombre, id: app.id, ruta: app.ruta),
            dueno: app.nombre,
            nivel: .maximo,
            costes: [.seDeshaceAlActualizar(app: app.nombre), .tiempoCPU],
            prevision: PrevisionCompresion(piezas, ocupan: ocupanTotal)
        )
    }

    /// Deduplicación APFS cross-zone segura:
    /// - Office SolutionPackages contra Microsoft Word / PowerPoint `sdx`
    /// - Zoom `VideoModel` contra `zoom.us.app/Contents`
    /// - `~/.codex` (computer-use, plugins, bundled assets…) contra `ChatGPT.app/Contents` (sin solapar con `codex-cli`)
    /// - Copias estáticas en `~/Library/Application Support` (`BraveSoftware`, `OpenBot`, `ai.opencode.desktop`, `Antigravity`)
    ///   contra `ChatGPT.app/Contents` y `Brave Browser.app/Contents` (saltando bases de datos, cachés y perfiles mutables)
    /// - Homebrew Python (`Cellar/python@*`) entre versiones distintas (>= 2)
    private func duplicadosCrossZone190(_ c: Contexto) -> [Elemento] {
        var r: [Elemento] = []
        let carpetasApps = Seguridad.carpetasDeApps

        // 1. Office SolutionPackages vs Microsoft Word / PowerPoint sdx.
        let officeCopias = Rutas.enHome("Library/Group Containers/UBF8T346G9.Office/SolutionPackages").path
        let officeFuentes = carpetasApps.flatMap { base in
            [base + "/Microsoft Word.app/Contents/Resources/sdx",
             base + "/Microsoft PowerPoint.app/Contents/Resources/sdx"]
        }.filter(Self.esCarpetaReal190)
        if Self.esCarpetaReal190(officeCopias), !officeFuentes.isEmpty,
           let el = Self.dedupCrossZone190(
               nombre: "Unir paquetes duplicados de Microsoft Office (SolutionPackages)",
               fuentes: officeFuentes,
               copiasDir: officeCopias,
               dueno: "Microsoft Office",
               detalleOrigen: "Microsoft Word/PowerPoint",
               enUso: .app(nombre: "Microsoft Office",
                           claves: ["com.microsoft.word", "com.microsoft.excel", "com.microsoft.powerpoint",
                                    "com.microsoft.outlook", "com.microsoft.onenote"]),
               requiere: nil
           ) {
            r.append(el)
        }

        // 2. zoom.us VideoModel vs zoom.us.app/Contents.
        let zoomCopias = Rutas.enHome("Library/Application Support/zoom.us/data/VideoModel").path
        let zoomFuentes = carpetasApps.map { $0 + "/zoom.us.app/Contents" }.filter(Self.esCarpetaReal190)
        if Self.esCarpetaReal190(zoomCopias), !zoomFuentes.isEmpty,
           let el = Self.dedupCrossZone190(
               nombre: "Unir modelos de vídeo duplicados de Zoom",
               fuentes: zoomFuentes,
               copiasDir: zoomCopias,
               dueno: "Zoom",
               detalleOrigen: "zoom.us.app",
               enUso: .app(nombre: "Zoom", claves: ["us.zoom.xos", "zoom.us", "Zoom"]),
               requiere: zoomFuentes.count == 1 ? zoomFuentes[0] : nil
           ) {
            r.append(el)
        }

        // Fuentes de solo lectura de ChatGPT.app y Brave Browser.app (solo si no se están actualizando).
        let chatgptFuentes = carpetasApps.compactMap { base -> String? in
            let app = base + "/ChatGPT.app"
            let contents = app + "/Contents"
            guard Self.esCarpetaReal190(contents),
                  c.procesos.actualizadorEnMarcha(id: "com.openai.codex", ruta: app) == nil,
                  c.procesos.actualizadorEnMarcha(id: "com.openai.chat", ruta: app) == nil else { return nil }
            return contents
        }
        let braveFuentes = carpetasApps.compactMap { base -> String? in
            let app = base + "/Brave Browser.app"
            let contents = app + "/Contents"
            guard Self.esCarpetaReal190(contents),
                  c.procesos.actualizadorEnMarcha(id: "com.brave.browser", ruta: app) == nil else { return nil }
            return contents
        }

        // 3. ~/.codex (computer-use, plugins, recursos empaquetados…) vs ChatGPT.app/Contents.
        //    Excluye `~/.codex/plugins/.plugin-appserver/codex-cli` (ya lo ofrece `copiaDelCodexDeChatGPT`) y todo estado mutable.
        let codexCopias = Rutas.enHome(".codex").path
        if Self.esCarpetaReal190(codexCopias), !chatgptFuentes.isEmpty,
           let el = Self.dedupCrossZone190(
               nombre: "Unir copias de Codex (~/.codex) con ChatGPT.app",
               fuentes: chatgptFuentes,
               copiasDir: codexCopias,
               dueno: "Codex",
               detalleOrigen: "ChatGPT.app",
               enUso: .app(nombre: "ChatGPT", claves: ["com.openai.codex", "com.openai.chat", "codex"]),
               requiere: chatgptFuentes.count == 1 ? chatgptFuentes[0] : nil,
               excluirMetadatosApp: true,
               excluirMutables: true,
               rutasExcluidas: [Rutas.enHome(".codex/plugins/.plugin-appserver/codex-cli").path]
           ) {
            r.append(el)
        }

        // 4. Copias estáticas en ~/Library/Application Support (BraveSoftware, OpenBot, ai.opencode.desktop, Antigravity)
        //    que coinciden con archivos de solo lectura en ChatGPT.app/Contents o Brave Browser.app/Contents.
        let appFuentes = chatgptFuentes + braveFuentes
        if !appFuentes.isEmpty {
            let detalleApps: String
            switch (chatgptFuentes.isEmpty, braveFuentes.isEmpty) {
            case (false, false): detalleApps = "ChatGPT.app / Brave Browser.app"
            case (false, true): detalleApps = "ChatGPT.app"
            case (true, false): detalleApps = "Brave Browser.app"
            case (true, true): detalleApps = "las apps instaladas"
            }
            let objetivosAppSupport: [(rel: String, dueno: String, nombre: String, enUso: EnUso)] = [
                ("Library/Application Support/BraveSoftware", "Brave Browser",
                 "Unir recursos estáticos duplicados de Brave Browser",
                 .app(nombre: "Brave Browser", claves: ["com.brave.Browser", "Brave Browser"])),
                ("Library/Application Support/OpenBot", "OpenBot",
                 "Unir recursos estáticos duplicados de OpenBot",
                 .app(nombre: "OpenBot", claves: ["openbot", "OpenBot"])),
                ("Library/Application Support/ai.opencode.desktop", "OpenCode",
                 "Unir recursos estáticos duplicados de OpenCode",
                 .app(nombre: "OpenCode", claves: ["ai.opencode.desktop", "OpenCode"])),
                ("Library/Application Support/Antigravity", "Antigravity",
                 "Unir recursos estáticos duplicados de Antigravity",
                 .app(nombre: "Antigravity", claves: ["com.google.antigravity", "Antigravity"])),
            ]
            for obj in objetivosAppSupport {
                let dir = Rutas.enHome(obj.rel).path
                guard Self.esCarpetaReal190(dir) else { continue }
                if let el = Self.dedupCrossZone190(
                    nombre: obj.nombre,
                    fuentes: appFuentes,
                    copiasDir: dir,
                    dueno: obj.dueno,
                    detalleOrigen: detalleApps,
                    enUso: obj.enUso,
                    requiere: appFuentes.count == 1 ? appFuentes[0] : nil,
                    excluirMetadatosApp: true,
                    excluirMutables: true
                ) {
                    r.append(el)
                }
            }
        }

        // 5. Homebrew Python entre versiones distintas (Cellar/python@* cuando haya >= 2).
        r += Self.dedupHomebrewPython190()
        return r
    }

    /// Une copias modificables en `copiasDir` que coinciden byte a byte con archivos de solo lectura en `fuentes`.
    private static func dedupCrossZone190(nombre: String, fuentes: [String], copiasDir: String,
                                          dueno: String, detalleOrigen: String,
                                          enUso: EnUso?, requiere: String?,
                                          excluirMetadatosApp: Bool = false,
                                          excluirMutables: Bool = false,
                                          rutasExcluidas: Set<String> = []) -> Elemento? {
        let copias = recolectarArchivosRegulares190(en: copiasDir, exigirDuenoPropio: true,
                                                    excluirMetadatosApp: excluirMetadatosApp,
                                                    exigirModificable: true,
                                                    excluirMutables: excluirMutables,
                                                    rutasExcluidas: rutasExcluidas)
        guard !copias.isEmpty else { return nil }
        let tamanosNecesarios = Set(copias.map(\.estado.tamano))

        // Indexar únicamente archivos de las fuentes cuyo tamaño exista en `copias`.
        var fuentesPorTamano: [Int64: [CandidatoArchivo190]] = [:]
        for fuenteDir in fuentes {
            for f in recolectarArchivosRegulares190(en: fuenteDir, exigirDuenoPropio: false,
                                                    excluirMetadatosApp: false, exigirModificable: false)
            where tamanosNecesarios.contains(f.estado.tamano) {
                fuentesPorTamano[f.estado.tamano, default: []].append(f)
            }
        }
        guard !fuentesPorTamano.isEmpty else { return nil }

        // Cachés perezosas de huellas de fuentes para evitar releer el mismo original varias veces.
        var parcialFuente: [String: String] = [:]
        var shaFuente: [String: String] = [:]
        var infoFuente: [String: Privado.Info?] = [:]

        var grupos: [Clonacion] = []
        var rutasUnidas: [URL] = []
        var piezas: [PrevisionCompresion.Archivo] = []
        var ahorroTotal: Int64 = 0
        var ocupanTotal: Int64 = 0
        var ultimo: Date?

        for copia in copias {
            guard let candidatos = fuentesPorTamano[copia.estado.tamano], !candidatos.isEmpty,
                  let infoC = Privado.consultar(copia.ruta) else { continue }
            let ahorro = copia.comprimido ? (infoC.copias == 1 ? copia.estado.ocupa : 0) : min(infoC.privado, copia.estado.ocupa)
            guard ahorro > 0 else { continue }

            var parcialC: String?
            var shaC: String?
            for orig in candidatos {
                guard orig.estado.dispositivo == copia.estado.dispositivo,
                      orig.estado.inodo != copia.estado.inodo else { continue }
                let infoO: Privado.Info?
                if let cached = infoFuente[orig.ruta] {
                    infoO = cached
                } else {
                    let leido = Privado.consultar(orig.ruta)
                    infoFuente[orig.ruta] = leido
                    infoO = leido
                }
                if let io = infoO, infoC.clon != 0, infoC.clon == io.clon { continue }

                if parcialC == nil { parcialC = Huella.parcial(URL(fileURLWithPath: copia.ruta), tamano: copia.estado.tamano) }
                guard let pc = parcialC else { break }
                let po = parcialFuente[orig.ruta] ?? {
                    let h = Huella.parcial(URL(fileURLWithPath: orig.ruta), tamano: orig.estado.tamano) ?? ""
                    parcialFuente[orig.ruta] = h
                    return h
                }()
                guard !po.isEmpty, pc == po else { continue }

                // Para > 128 KiB verificamos SHA-256 completo; para <= 128 KiB, Huella.parcial ya leyó todo el archivo con SHA-256.
                if copia.estado.tamano > limiteHuellaCompleta190 {
                    if shaC == nil { shaC = Huella.sha256(URL(fileURLWithPath: copia.ruta)) }
                    guard let sc = shaC else { break }
                    let so = shaFuente[orig.ruta] ?? {
                        let h = Huella.sha256(URL(fileURLWithPath: orig.ruta)) ?? ""
                        shaFuente[orig.ruta] = h
                        return h
                    }()
                    guard !so.isEmpty, sc == so else { continue }
                }

                grupos.append(Clonacion(
                    original: .init(ruta: orig.ruta, tamano: orig.estado.tamano, modificado: orig.estado.modificado),
                    copias: [.init(ruta: copia.ruta, tamano: copia.estado.tamano, modificado: copia.estado.modificado)]
                ))
                rutasUnidas.append(URL(fileURLWithPath: copia.ruta))
                piezas.append(.init(ruta: copia.ruta, ahorro: ahorro))
                ahorroTotal += ahorro
                ocupanTotal += copia.estado.ocupa
                let fecha = Date(timeIntervalSince1970: TimeInterval(copia.estado.modificado.s))
                ultimo = ultimo.map { max($0, fecha) } ?? fecha
                break
            }
        }

        guard let primero = grupos.first, ahorroTotal >= 1_000_000 else { return nil }
        let clonacion = Clonacion(original: primero.original, copias: primero.copias, otros: Array(grupos.dropFirst()))
        return Elemento(
            nombre: nombre,
            detalle: "\(Formato.numero(grupos.count)) \(grupos.count == 1 ? "archivo idéntico" : "archivos idénticos") en \(Formato.rutaCorta(copiasDir)) que ya existen dentro de \(detalleOrigen).",
            consecuencia: "No se borra nada ni cambia ninguna ruta: cada archivo sigue en su sitio con sus permisos y fechas, pero el disco guarda su contenido una sola vez junto a \(detalleOrigen) y ahorras unos \(Formato.bytes(ahorroTotal)). \(detalleOrigen) solo se lee y no se modifica.",
            rutas: rutasUnidas,
            tamanoFijo: ahorroTotal,
            ultimoUso: ultimo,
            categoria: .duplicados,
            riesgo: .seguro,
            seleccionado: true,
            accion: .clonar(clonacion),
            motivos: [
                .bien("square.on.square", "Sin borrar nada",
                      "Cambia las copias en \(Formato.rutaCorta(copiasDir)) por clones APFS de los archivos de \(detalleOrigen) sin tocar la app."),
                .info("checkmark.seal.fill", "Idénticas (SHA-256)",
                      "Verificadas por tamaño, huella parcial y SHA-256 completo, y revalidadas byte a byte al clonar. Entra en «Liberar al máximo»."),
            ],
            enUso: enUso,
            dueno: dueno,
            nivel: .maximo,
            costes: [.tiempoCPU],
            prevision: PrevisionCompresion(piezas, ocupan: ocupanTotal, requiere: requiere)
        )
    }

    /// Deduplica archivos idénticos >= 64 KiB entre versiones distintas de `Cellar/python@*` de Homebrew.
    private static func dedupHomebrewPython190() -> [Elemento] {
        var r: [Elemento] = []
        for prefijo in Rutas.homebrew {
            let cellar = prefijo + "/Cellar"
            guard esCarpetaPropia190(cellar) else { continue }
            let pythons = hijosNombres190(cellar)
                .filter { $0.hasPrefix("python@") && esCarpetaPropia190(cellar + "/" + $0) }
                .sorted { compararVersion(String($1.dropFirst(7)), String($0.dropFirst(7))) } // más nueva primero
            guard pythons.count >= 2 else { continue }

            struct ArchivoPython {
                let version: String
                let candidato: CandidatoArchivo190
            }
            var todos: [ArchivoPython] = []
            for v in pythons {
                let archivos = recolectarArchivosRegulares190(en: cellar + "/" + v, exigirDuenoPropio: true,
                                                              excluirMetadatosApp: false, exigirModificable: true)
                todos += archivos.map { ArchivoPython(version: v, candidato: $0) }
            }

            // 1. Agrupar por tamaño y exigir presencia en >= 2 versiones distintas de python@*.
            var porTamano: [Int64: [ArchivoPython]] = [:]
            for a in todos { porTamano[a.candidato.estado.tamano, default: []].append(a) }
            var candidatos: [ArchivoPython] = []
            for (_, g) in porTamano where Set(g.map(\.version)).count >= 2 {
                candidatos += g
            }
            guard !candidatos.isEmpty else { continue }

            // 2. Huella parcial (cubre el archivo entero con SHA-256 hasta 128 KiB).
            var porParcial: [String: [ArchivoPython]] = [:]
            for a in candidatos {
                if let h = Huella.parcial(URL(fileURLWithPath: a.candidato.ruta), tamano: a.candidato.estado.tamano) {
                    porParcial["\(a.candidato.estado.tamano):\(h)", default: []].append(a)
                }
            }
            let gruposParcial = porParcial.filter { Set($0.value.map(\.version)).count >= 2 }
            guard !gruposParcial.isEmpty else { continue }

            // 3. SHA-256 completo para > 128 KiB (para <= 128 KiB, Huella.parcial ya es SHA-256 completo).
            var porHash: [String: [ArchivoPython]] = [:]
            for (claveParcial, grupo) in gruposParcial {
                if grupo[0].candidato.estado.tamano <= limiteHuellaCompleta190 {
                    porHash[claveParcial] = grupo
                } else {
                    for a in grupo {
                        if let h = Huella.sha256(URL(fileURLWithPath: a.candidato.ruta)) {
                            porHash["\(a.candidato.estado.tamano):\(h)", default: []].append(a)
                        }
                    }
                }
            }

            var grupos: [Clonacion] = []
            var rutasUnidas: [URL] = []
            var piezas: [PrevisionCompresion.Archivo] = []
            var ahorroTotal: Int64 = 0
            var ocupanTotal: Int64 = 0
            var ultimo: Date?

            for (_, iguales) in porHash where Set(iguales.map(\.version)).count >= 2 {
                let conInfo: [(ap: ArchivoPython, info: Privado.Info)] = iguales.compactMap { ap in
                    guard let info = Privado.consultar(ap.candidato.ruta) else { return nil }
                    return (ap, info)
                }
                guard let disco = conInfo.first?.ap.candidato.estado.dispositivo else { continue }
                let delDisco = conInfo.filter { $0.ap.candidato.estado.dispositivo == disco }
                // Ordenar por versión más nueva primero (`pythons` ya está de más nueva a más vieja).
                let ordenVersion = Dictionary(uniqueKeysWithValues: pythons.enumerated().map { ($1, $0) })
                let ordenados = delDisco.sorted { a, b in
                    let va = ordenVersion[a.ap.version] ?? Int.max
                    let vb = ordenVersion[b.ap.version] ?? Int.max
                    return va != vb ? va < vb : a.ap.candidato.ruta < b.ap.candidato.ruta
                }
                guard let fuente = ordenados.first(where: { $0.ap.candidato.comprimido }) ?? ordenados.first else { continue }
                var copiasGrupo: [(ap: ArchivoPython, ahorro: Int64)] = []
                for item in ordenados where item.ap.candidato.ruta != fuente.ap.candidato.ruta {
                    // Solo deduplicar versiones distintas respecto al original.
                    guard item.ap.version != fuente.ap.version else { continue }
                    if fuente.info.clon != 0 && item.info.clon == fuente.info.clon { continue }
                    let ahorro = item.ap.candidato.comprimido
                        ? (item.info.copias == 1 ? item.ap.candidato.estado.ocupa : 0)
                        : min(item.info.privado, item.ap.candidato.estado.ocupa)
                    guard ahorro > 0 else { continue }
                    copiasGrupo.append((item.ap, ahorro))
                }
                guard !copiasGrupo.isEmpty else { continue }
                grupos.append(Clonacion(
                    original: .init(ruta: fuente.ap.candidato.ruta,
                                    tamano: fuente.ap.candidato.estado.tamano,
                                    modificado: fuente.ap.candidato.estado.modificado),
                    copias: copiasGrupo.map {
                        .init(ruta: $0.ap.candidato.ruta,
                              tamano: $0.ap.candidato.estado.tamano,
                              modificado: $0.ap.candidato.estado.modificado)
                    }
                ))
                for (ap, ahorro) in copiasGrupo {
                    rutasUnidas.append(URL(fileURLWithPath: ap.candidato.ruta))
                    piezas.append(.init(ruta: ap.candidato.ruta, ahorro: ahorro))
                    ahorroTotal += ahorro
                    ocupanTotal += ap.candidato.estado.ocupa
                    let fecha = Date(timeIntervalSince1970: TimeInterval(ap.candidato.estado.modificado.s))
                    ultimo = ultimo.map { max($0, fecha) } ?? fecha
                }
            }

            guard let primero = grupos.first, ahorroTotal >= 1_000_000 else { continue }
            let clonacion = Clonacion(original: primero.original, copias: primero.copias, otros: Array(grupos.dropFirst()))
            r.append(Elemento(
                nombre: "Unir archivos duplicados entre versiones de Python de Homebrew",
                detalle: "\(Formato.numero(rutasUnidas.count)) \(rutasUnidas.count == 1 ? "archivo idéntico" : "archivos idénticos") repetidos entre \(Formato.lista(pythons)) en \(Formato.rutaCorta(cellar)).",
                consecuencia: "No se borra nada ni se desinstala ninguna versión de Python: cada archivo sigue en su sitio con sus permisos y fechas, pero el disco guarda los datos una sola vez como clones APFS y ahorras unos \(Formato.bytes(ahorroTotal)).",
                rutas: rutasUnidas,
                tamanoFijo: ahorroTotal,
                ultimoUso: ultimo,
                categoria: .duplicados,
                riesgo: .seguro,
                seleccionado: true,
                accion: .clonar(clonacion),
                motivos: [
                    .bien("square.on.square", "Sin borrar nada",
                          "Deduplica con clones APFS los archivos idénticos repetidos entre \(Formato.lista(pythons))."),
                    .info("checkmark.seal.fill", "Idénticas (SHA-256)",
                          "Verificadas con tamaño, huella parcial y SHA-256 completo, y revalidadas byte a byte al clonar."),
                ],
                enUso: .proceso(nombre: "Homebrew", patron: "/library/homebrew/brew."),
                dueno: "Homebrew",
                nivel: .maximo,
                costes: [.tiempoCPU],
                prevision: PrevisionCompresion(piezas, ocupan: ocupanTotal)
            ))
        }
        return r
    }
}
