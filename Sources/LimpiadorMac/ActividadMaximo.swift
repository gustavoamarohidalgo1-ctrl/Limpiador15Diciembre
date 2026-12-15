import Foundation

/// La aplicación que lanzó una prueba puede estar varios procesos por encima de
/// Gradle o del emulador. Incluso un cierre suave puede interrumpir esa prueba.
struct TrabajoAndroid {
    var apps = Set<String>()
    var pids = Set<pid_t>()

    init(_ procesos: Procesos, raices: [String]? = nil) {
        let sesiones = raices ?? Rutas.tuyoEnTmp().filter(SesionAndroidTemporal.reservada)
        guard !sesiones.isEmpty else { return }
        for ruta in sesiones {
            pids.formUnion(procesos.abiertos.procesos(dentroDe: ruta))
            let prefijo = ruta.lowercased() + "/"
            let alias = prefijo.hasPrefix("/private/tmp/") ? String(prefijo.dropFirst(8)) : prefijo
            for (pid, linea) in zip(procesos.pidsDeLineas, procesos.lineas)
                where linea.contains(prefijo) || linea.contains(alias) {
                pids.insert(pid)
            }
            for prog in procesos.programas where prog.ruta.hasPrefix(ruta + "/") { pids.insert(prog.pid) }
        }
        var pendientes = Array(pids)
        while let pid = pendientes.popLast() {
            guard let padre = procesos.padres[pid], padre > 1, pids.insert(padre).inserted else { continue }
            pendientes.append(padre)
        }
        for app in procesos.apps where app.normal && pids.contains(app.pid) {
            apps.insert(app.bundleID.lowercased())
        }
    }
}

/// Usa la misma captura que el plan. Un servidor de agentes o un ayudante
/// gráfico puede vivir tanto como la app. Una sesión abierta o un comando
/// descendiente son indicios de trabajo que un ⌘Q podría interrumpir.
struct ProteccionAgentes {
    private let fiable: Bool
    private let protegidas: Set<String>
    let nombres: [String]

    private static let ejecutables: Set<String> = [
        "codex", "claude", "claude-code", "cursor-agent", "gemini", "opencode", "aider",
        "swift", "swiftc", "swift-frontend", "swift-build", "xcodebuild", "clang", "clang++",
        "cargo", "rustc", "rustup", "tsrs", "biome", "javac", "java", "gradle", "gradlew",
        "kotlinc", "aapt2", "emulator", "adb", "make", "cmake", "ninja", "git", "docker",
        "node", "deno", "bun", "npm", "npx", "pnpm", "yarn", "python", "python3",
        "ruby", "perl", "php", "go", "dotnet", "ffmpeg", "rsync", "curl", "wget", "unzip"
    ]

    private static func esPuente(_ nombre: String, ruta: String, linea: String) -> Bool {
        if nombre == "codex" {
            let args = linea.split(separator: " ")
            guard !args.contains("exec") else { return false }
            return args.contains("app-server") || args.contains("exec-server") || args.contains("mcp-server")
        }
        let ruta = ruta.lowercased()
        if nombre == "node" && ruta.contains("/codex/artifact-sessions/") {
            return linea.contains("/host-daemon.mjs")
        }
        guard ruta.contains("/contents/resources/") else { return false }
        if nombre == "node" && ruta.contains("/cua_node/bin/") { return linea.contains("/server.mjs") }
        return nombre == "node_repl" || nombre == "codex-code-mode-host"
    }

    init(_ p: Procesos, raicesAndroid: [String]? = nil) {
        fiable = p.fiable
        guard p.fiable else {
            protegidas = []
            nombres = []
            return
        }
        let apps = p.apps.filter { $0.normal && !$0.bundleID.isEmpty && $0.pid > 1 }
        var activas = TrabajoAndroid(p, raices: raicesAndroid).apps
        var pids = Set<pid_t>()
        for carpeta in [".codex/sessions", ".claude/projects", ".local/share/opencode/storage/session"] {
            pids.formUnion(p.abiertos.procesos(dentroDe: Rutas.enHome(carpeta).path))
        }
        var argumentos = [pid_t: String]()
        for (pid, linea) in zip(p.pidsDeLineas, p.lineas) where pid > 1 { argumentos[pid] = linea }
        let ventanas = Set(apps.map(\.pid))
        var puentes = Set<pid_t>()
        func registrar(_ pid: pid_t, ruta: String, linea: String) {
            let nombre = Rutas.nombre(ruta).lowercased()
            if Self.esPuente(nombre, ruta: ruta, linea: linea) {
                puentes.insert(pid)
            } else if Self.ejecutables.contains(nombre) || ArchivosAbiertos.terminales.contains(nombre)
                || nombre.hasPrefix("python3.") || nombre.hasPrefix("qemu-system-")
                || nombre.hasPrefix("cargo-") || nombre.hasPrefix("gradle-") {
                pids.insert(pid)
            }
        }
        for programa in p.programas {
            let linea = argumentos.removeValue(forKey: programa.pid) ?? ""
            guard !ventanas.contains(programa.pid) else { continue }
            registrar(programa.pid, ruta: programa.ruta, linea: linea)
        }
        // Una captura parcial puede incluir el proceso de ps sin su ruta en
        // libproc. No dejar desprotegido un comando por esa diferencia.
        for (pid, linea) in argumentos where !ventanas.contains(pid) {
            guard let primero = linea.split(separator: " ", maxSplits: 1).first else { continue }
            registrar(pid, ruta: String(primero), linea: linea)
        }
        // También hay ejecutables propios del proyecto lanzados directamente
        // por el servidor de tareas, sin una shell ni un intérprete de por medio.
        for (pid, padre) in p.padres where puentes.contains(padre) && !puentes.contains(pid) {
            pids.insert(pid)
        }

        // La tarea puede proceder de una terminal dentro de un editor, con
        // varios procesos intermedios. Los PID repetidos no forman un bucle.
        var pendientes = Array(pids)
        while let pid = pendientes.popLast() {
            guard let padre = p.padres[pid], padre > 1, pids.insert(padre).inserted else { continue }
            pendientes.append(padre)
        }
        // Si se perdió el padre, la ruta del agente dentro del paquete aún
        // identifica a la app. Nunca se buscan coincidencias parciales de nombre.
        let editores = Set(p.proyectosEnEditores.values).union(p.editoresSinLeer)
        for app in apps {
            let dentroDelPaquete = app.url.map { url in
                p.programas.contains { pids.contains($0.pid) && $0.ruta.hasPrefix(url.path + "/") }
            } ?? false
            if pids.contains(app.pid) || editores.contains(app.nombre) || dentroDelPaquete {
                activas.insert(app.bundleID.lowercased())
            }
        }
        protegidas = activas
        nombres = Set(apps.filter { activas.contains($0.bundleID.lowercased()) }.map(\.nombre)).sorted()
    }

    func impideCerrar(_ bundleID: String) -> Bool {
        !fiable || bundleID.isEmpty || protegidas.contains(bundleID.lowercased())
    }

    /// No cerrar otra instancia que se haya iniciado tras la captura revisada.
    func permiteCerrar(_ bundleID: String, captura: Procesos, actuales: Set<pid_t>) -> Bool {
        let id = bundleID.lowercased()
        guard captura.fiable, !impideCerrar(id), !CierreDeApps.nunca.contains(id),
              Bundle.main.bundleIdentifier?.lowercased() != id else { return false }
        let vistos = Set(captura.apps.filter { $0.normal && $0.bundleID.lowercased() == id }.map(\.pid))
        return !actuales.isEmpty && actuales.allSatisfy { $0 > 1 && $0 != getpid() } && vistos == actuales
    }
}

/// Solo cifras agregadas. El tamaño asignado puede incluir clones APFS. Nunca se
/// suma al plan ni se atribuye una variación del volumen a un proceso concreto.
struct HuellaMaximo: Sendable {
    static let clave = "maximo.tamanosPorGrupo.v1"
    private static let caches = [
        "Brave": "Library/Caches/BraveSoftware",
        "Componentes de Brave": "Library/Application Support/BraveSoftware/Brave-Browser/component_crx_cache",
        "Actualizaciones de Antigravity": "Library/Caches/com.google.antigravity",
        "ChatGPT": "Library/Caches/Codex",
        "Electron de OpenBot": "Library/Caches/OpenBot/electron-dist",
        "Tectonic": "Library/Caches/TectonicProject.Tectonic",
        "Bun": ".bun/install/cache",
        "npm": ".npm",
        "Gradle": ".gradle/caches"
    ]
    let bytes: [String: Int64]

    static func medir() -> Self {
        var valores = caches.mapValues { Tamanos.recorriendo(Rutas.enHome($0).path) }
        let temporales = Rutas.tuyoEnTmp()
        valores["Pruebas de Android"] = temporales
            .filter(SesionAndroidTemporal.esRaiz)
            .reduce(Int64(0)) { $0 + Tamanos.recorriendo($1) }
        valores["Pruebas de SIGA"] = temporales.filter(OptimizacionSIGA.reservada)
            .reduce(Int64(0)) { $0 + Tamanos.recorriendo($1) }
        valores.merge(medirOpenBot(en: Rutas.enHome("Downloads"))) { _, nuevo in nuevo }
        return Self(bytes: valores)
    }

    /// La salida de Cargo se regenera al compilar y está fuera de .openbot-build.
    /// Solo se guardan sumas por tipo de salida, sin nombres de proyectos ni rutas.
    static func medirOpenBot(en descargas: URL) -> [String: Int64] {
        let proyectos = Rutas.hijos(descargas).filter {
            $0.lastPathComponent.lowercased().hasPrefix("openbot") && Rutas.esCarpeta($0) && Rutas.real($0) == $0.path
        }
        let grupos = [
            "Dependencias de OpenBot": "node_modules",
            "Compilación y cachés de OpenBot": ".openbot-build",
            "Cargo de OpenBot": "native/target"
        ]
        return grupos.mapValues { ruta in
            proyectos.reduce(Int64(0)) { total, proyecto in
                let salida = proyecto.appendingPathComponent(ruta)
                guard Rutas.esCarpeta(salida), Rutas.real(salida) == salida.path else { return total }
                return total + Tamanos.recorriendo(salida.path)
            }
        }
    }

    func guardar(en preferencias: UserDefaults = .standard) {
        preferencias.set(bytes, forKey: Self.clave)
    }

    func crecimiento(en preferencias: UserDefaults = .standard) -> [String] {
        guard let anterior = preferencias.dictionary(forKey: Self.clave) as? [String: NSNumber] else { return [] }
        return bytes.compactMap { (nombre, actual) -> (String, Int64)? in
            guard let antes = anterior[nombre]?.int64Value, antes >= 0, actual >= antes,
                  actual - antes >= 50_000_000 else { return nil }
            return (nombre, actual - antes)
        }
        .sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
        .prefix(3)
        .map { "\($0.0) +\(Formato.bytes($0.1))" }
    }
}

extension ModoSpotlightMaximo {
    /// Sugerir U4 solo si la medición de Spotlight supera a U3 en al menos 1 GB.
    static func sugerido(_ datos: DatosDelSistema.DesglosePurgable?) -> Self {
        guard let datos, datos.spotlightUrgencia3 >= 0,
              datos.spotlightUrgencia4 > datos.spotlightUrgencia3,
              datos.spotlightUrgencia4 - datos.spotlightUrgencia3 >= 1_000_000_000 else {
            return .conservadorU3
        }
        return .completoU4
    }
}
