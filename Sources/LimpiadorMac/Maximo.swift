import AppKit
import Foundation

// «Liberar al máximo»: qué se limpiaría por niveles (`PlanMaximo`) y las apps abiertas que bloquean elementos Seguro
// (`CierreDeApps`, para «Cerrar y limpiar»). Aquí no se borra nada: Limpiador hace el trabajo.

extension Elemento {
    /// Vuelve a mirar si algo lo usa, con una captura nueva (por si desde el análisis se cerró o se abrió algo). Si ya no
    /// lo usa nadie, quita los avisos de uso; si no se pudo mirar (`fiable` false), no cambia nada.
    mutating func comprobarUso(_ p: Procesos) {
        guard p.fiable else { return }
        motivos.removeAll { $0.icono == "questionmark.app.dashed" }
        // «Cambió hace poco» (regla 6 del Evaluador) deja de valer cuando lleva 30 minutos sin cambios. Lo último que cambió
        // pasa a ser la referencia: si algo cambia después, Limpiador no lo toca.
        if motivos.contains(where: { $0.icono == Evaluador.iconoReciente }) {
            let limite = Int(Date().timeIntervalSince1970) - 30 * 60
            let ultimo = Fechas.ultimoCambio(rutas.map(\.path), despuesDe: limite)
            if ultimo <= limite {
                motivos.removeAll { $0.icono == Evaluador.iconoReciente }
                if ultimo > 0 { cambioAnalizado = max(cambioAnalizado ?? .distantPast, Date(timeIntervalSince1970: TimeInterval(ultimo))) }
            }
        }
        let quien = p.quienUsa(self)
        if abiertoAhora && quien == nil {
            abiertoAhora = false
            usadoPor = nil
            motivos.removeAll { $0.icono == "macwindow.badge.plus" || $0.icono == "play.circle.fill" }
        } else if let quien {
            abiertoAhora = true
            usadoPor = quien
        }
    }

    /// No tiene más avisos que los de «algo lo usa ahora» (que se vuelven a mirar en el momento).
    var soloAvisosDeUso: Bool { avisos.allSatisfy { Evaluador.iconosDeUso.contains($0.icono) } }
}

/// Una app abierta con ventana (Brave, por ejemplo) que no deja limpiar elementos Seguro: son suyos (sus cachés) o tiene
/// abierto algo de ellos. «Cerrar y limpiar» la cierra como ⌘Q y limpia solo esos elementos.
struct BloqueoDeApp: Identifiable, Hashable, Sendable {
    var id: String { bundleID }
    /// En minúsculas, como lo guarda `Procesos`.
    let bundleID: String
    let nombre: String
    /// Dónde está la app, para volver a abrirla.
    let url: URL?
    /// Los elementos que bloquea (todos Seguro y marcables si la app estuviera cerrada).
    let elementos: [Elemento.ID]
    /// Lo que también se termina al cerrarla (las sesiones de Claude Code que lanzó Claude…), para decirlo antes.
    var aviso: String? = nil
}

/// Lo que pasó al pedir cerrar una app con «Cerrar y limpiar».
struct CierreDeApp {
    enum Estado { case cerrando, noSeCerro, limpiada, reabierta }
    let bloqueo: BloqueoDeApp
    var estado: Estado = .cerrando
    /// La limpieza de lo que bloqueaba, cuando ya se cerró.
    var resultado: ResultadoLimpieza?
}

/// Cerrar una app abierta para poder limpiar lo suyo, siempre tras un clic: como ⌘Q (`NSRunningApplication.terminate`),
/// nunca a la fuerza. Si la app pregunta algo (guardar un documento) o no se cierra, no se toca nada.
enum CierreDeApps {
    /// Apps que no se ofrece cerrar: las que forman parte del sistema (el Finder, el Dock…) y esta misma.
    static let nunca: Set<String> = ["com.apple.finder", "com.apple.dock", "com.apple.systemuiserver", "com.apple.loginwindow",
                                     "com.apple.controlcenter", "com.gustavo.limpiadormac"]

    /// Las apps que bloquean elementos que se marcarían si estuvieran cerradas, de la que más bloquea a la que menos. Un
    /// elemento solo cuenta si lo bloquea una sola app con ventana y nada más (un programa suelto, Gradle, un emulador):
    /// si no, cerrarla no lo liberaría.
    static func bloqueos(_ elementos: [Elemento], _ p: Procesos) -> [BloqueoDeApp] {
        guard p.fiable else { return [] }
        let propia = getpid()
        var porApp: [String: [Elemento]] = [:]
        // Lo que se borra, lo que se compacta (SQLite), las uniones por clon y las compresiones (apps, entornos y cachés).
        for el in elementos where el.marcable && el.riesgo == .seguro
            && (el.accion == .borrar || el.accion.compactaBase || el.accion.comprime || el.accion.une)
            && el.soloAvisosDeUso && !el.desmarcadoAMano {
            guard p.quienUsa(el) != nil, let apps = appsQueLoBloquean(el, p), apps.count == 1, let id = apps.first,
                  !nunca.contains(id), !p.apps.contains(where: { $0.bundleID == id && $0.pid == propia }) else { continue }
            porApp[id, default: []].append(el)
        }
        return porApp.map { id, lista in
            let app = p.apps.first { $0.bundleID == id && $0.normal }
            let nombre = app?.nombre ?? id
            return (BloqueoDeApp(bundleID: id, nombre: nombre, url: app?.url, elementos: lista.map(\.id),
                                 aviso: avisoAlCerrar(id, nombre: nombre, p)),
                    Totales.sumaSinRepetir(lista))
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    /// Las apps con ventana que hay detrás de todo lo que usa el elemento ahora mismo: la app a la que pertenece (`.app`)
    /// y las que tienen abierto algo de sus rutas. nil si algo más lo usa (otro tipo de `enUso`, o un proceso que no es
    /// de ninguna app con ventana).
    static func appsQueLoBloquean(_ el: Elemento, _ p: Procesos) -> Set<String>? {
        var r = Set<String>()
        if let uso = el.enUso, p.quienUsa(uso) != nil {
            switch uso {
            case .app(_, let claves):
                guard let apps = p.appsQueCierran(claves) else { return nil }
                r.formUnion(apps)
            case .appInstalada(_, let id, let ruta):
                guard p.actualizadorEnMarcha(id: id, ruta: ruta) == nil,
                      !id.isEmpty, let apps = p.appsQueCierran([id]) else { return nil }
                r.formUnion(apps)
            default:
                return nil
            }
        }
        // Todos los que tienen algo abierto en sus rutas, no solo el primero que se vio: si uno no es de una app con
        // ventana, cerrar la otra no lo libera.
        for u in el.rutasVigiladas {
            for pid in p.abiertos.procesos(dentroDe: u.path) {
                guard let id = p.appConVentana(pid: pid) else { return nil }
                r.insert(id)
            }
        }
        return r.isEmpty ? nil : r
    }

    /// Pide a la app que se cierre como con ⌘Q (puede guardar, preguntar o negarse). Devuelve cuántas instancias
    /// regulares estaban abiertas y los PIDs que aceptaron la petición `terminate()`. Nunca usa `forceTerminate`.
    static func solicitarCierre(_ bundleID: String) -> (encontradas: Int, pids: [pid_t]) {
        let abiertas = NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier?.lowercased() == bundleID && $0.activationPolicy == .regular }
        let aceptaron = abiertas.filter { $0.terminate() }.map(\.processIdentifier)
        return (abiertas.count, aceptaron)
    }

    /// Pide a la app que se cierre como con ⌘Q (puede guardar, preguntar o negarse). Devuelve los procesos a los que se les
    /// pidió (vacío si no estaba abierta o no se pudo pedir). Nunca usa `forceTerminate`.
    @discardableResult
    static func pedirCierre(_ bundleID: String) -> [pid_t] {
        solicitarCierre(bundleID).pids
    }

    /// Espera hasta `maximo` segundos a que terminen esos procesos. true si terminaron todos.
    static func esperarCierre(_ pids: [pid_t], maximo: TimeInterval = 20) -> Bool {
        guard !pids.isEmpty else { return false }
        let limite = Date().addingTimeInterval(maximo)
        while true {
            if pids.allSatisfy({ kill($0, 0) != 0 && errno == ESRCH }) { return true }
            if Date() > limite { return false }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    /// Después de cerrar una app, sus ayudantes tardan un poco en terminar y soltar lo que tenían abierto: vuelve a mirar
    /// cada segundo, como mucho `maximo` segundos, hasta que nada use esos elementos. Devuelve la última captura.
    static func esperarQueSuelte(_ elementos: [Elemento], maximo: TimeInterval = 10,
                                 capturar: () -> Procesos = { Procesos.capturar() }) -> Procesos {
        let limite = Date().addingTimeInterval(maximo)
        var p = capturar()
        while p.fiable && elementos.contains(where: { p.quienUsa($0) != nil }) && Date() < limite {
            Thread.sleep(forTimeInterval: 1)
            p = capturar()
        }
        return p
    }
}

/// Daemons ociosos de Gradle/Kotlin en segundo plano que retienen cachés seguras (p. ej. `~/.gradle/caches`)
/// incluso cuando no se está compilando nada. Se detienen suavemente con `SIGTERM` solo tras clic del usuario.
struct BloqueoDeGradle: Equatable, Sendable {
    let versiones: [String]
    let pids: [pid_t]
    /// True si hay una compilación activa (wrapper, javac, kotlinc, aapt2, r8): en ese caso no se ofrece detenerlo.
    let compilando: Bool
    let elementos: [Elemento.ID]
    let bytes: Int64
}

enum CierreDeGradle {
    /// Detecta elementos Seguro bloqueados únicamente por los daemons de Gradle/Kotlin del usuario (incluyendo cachés
    /// recientes de Gradle y la compresión de Android Studio cuando la app está cerrada pero Gradle usa su JBR interno).
    static func bloqueo(_ elementos: [Elemento], _ p: Procesos) -> BloqueoDeGradle? {
        guard p.fiable, !p.pidsGradleDaemon.isEmpty else { return nil }
        let pidsSet = Set(p.pidsGradleDaemon)
        guard TrabajoAndroid(p).pids.isDisjoint(with: pidsSet) else { return nil }
        var lista: [Elemento] = []
        for el in elementos where el.marcable && el.riesgo == .seguro
            && (el.accion == .borrar || el.accion.comprime || el.accion.une)
            && el.soloAvisosDeUso && !el.desmarcadoAMano {
            guard p.quienUsa(el) != nil else { continue }
            var bloqueadoSoloPorGradle = false
            switch el.enUso {
            case .gradle, .gradleVersion:
                bloqueadoSoloPorGradle = true
            case .appInstalada(_, let id, let ruta) where el.accion.comprimeApps:
                // Si Android Studio está cerrado como app GUI, pero un GradleDaemon está ejecutando su JBR interno
                // (`/Applications/Android Studio.app/Contents/jbr/...`), detener el daemon desbloquea comprimir la app.
                let idLow = id.lowercased()
                guard !p.apps.contains(where: { $0.bundleID == idLow && $0.normal }),
                      p.actualizadorEnMarcha(id: id, ruta: ruta) == nil else { break }
                let prefijo = ruta.hasSuffix("/") ? ruta : ruta + "/"
                let usandoApp = p.programas.filter { $0.ruta.hasPrefix(prefijo) }
                if !usandoApp.isEmpty && usandoApp.allSatisfy({ pidsSet.contains($0.pid) }) {
                    bloqueadoSoloPorGradle = true
                }
            case .none:
                bloqueadoSoloPorGradle = el.dueno == "Gradle"
            default:
                bloqueadoSoloPorGradle = false
            }
            guard bloqueadoSoloPorGradle else { continue }
            // Si algún otro proceso ajeno a los daemons de Gradle/Kotlin tiene algo abierto dentro, detener Gradle no lo liberaría.
            let otroAbierto = el.rutasVigiladas.contains { u in
                p.abiertos.procesos(dentroDe: u.path).contains { !pidsSet.contains($0) }
            }
            guard !otroAbierto else { continue }
            lista.append(el)
        }
        let total = Totales.sumaSinRepetir(lista)
        guard !lista.isEmpty, total >= 50_000_000 else { return nil }
        return BloqueoDeGradle(versiones: p.versionesGradle.sorted(), pids: p.pidsGradleDaemon,
                               compilando: p.gradleCompilando, elementos: lista.map(\.id), bytes: total)
    }

    /// Envía `SIGTERM` suave únicamente a daemons de Gradle/Kotlin propiedad de tu usuario y espera hasta 12 s a que terminen.
    /// Nunca usa `SIGKILL`.
    static func detenerDaemons(_ pids: [pid_t], captura: Procesos = Procesos.capturar()) -> Bool {
        let elegidos = Set(pids)
        guard !elegidos.isEmpty, captura.fiable, !captura.gradleCompilando,
              elegidos == Set(captura.pidsGradleDaemon),
              TrabajoAndroid(captura).pids.isDisjoint(with: elegidos),
              elegidos.allSatisfy({ sigueSiendoDaemon($0, captura: captura, actual: Procesos.identidadGradle($0)) })
        else { return false }
        // Volver a comprobar cada PID justo antes de enviar la señal.
        for pid in elegidos {
            guard sigueSiendoDaemon(pid, captura: captura, actual: Procesos.identidadGradle(pid)),
                  kill(pid, SIGTERM) == 0 else { return false }
        }
        return CierreDeApps.esperarCierre(Array(elegidos), maximo: 12)
    }

    static func sigueSiendoDaemon(_ pid: pid_t, captura: Procesos, actual: Procesos.IdentidadGradle?) -> Bool {
        guard pid > 1, pid != getpid(), captura.fiable, !captura.gradleCompilando,
              let identidad = captura.identidadesGradle[pid], identidad.clase.daemon else { return false }
        return identidad == actual
    }
}

/// Lo que haría «Liberar al máximo», por bloques, con lo que se sabe ahora (el análisis más una captura nueva de lo que
/// está en uso: los elementos ya deben llevar `comprobarUso`). No marca ni borra nada: lo usan la hoja de «Liberar al
/// máximo» y `--diagnostico --maximo`. Lo que no es Seguro nunca entra solo, en ningún bloque.
struct PlanMaximo {
    /// Se regenera solo o ya no se usa (nivel normal): lo mismo que marca el modo normal, más lo que se liberó desde el
    /// análisis. Sin internet.
    var regenera: [Elemento] = []
    /// Sin borrar nada: comprimir (nivel normal; apps y tu material, nivel máximo), unir copias idénticas y compactar el
    /// historial de git sin podar nada (nivel máximo).
    var sinBorrar: [Elemento] = []
    /// Cuesta volver a descargar o recompilar (nivel máximo): dependencias, wrappers, lo que se usó hace unas horas, las
    /// copias locales de iCloud…
    var cuesta: [Elemento] = []
    /// Apps abiertas que bloquean elementos Seguro: se ofrecen app por app con «Cerrar y limpiar».
    var cerrarApps: [BloqueoDeApp] = []
    /// Lo que marcaste tú y el análisis no marcaría (Revisar, Cuidado o Seguro con algún aviso): se respeta; lo que no es
    /// Seguro va a la Papelera. Lo que no es Seguro y no puede ir a ella (`sinPapelera`) no entra: va a `nunca`.
    var aMano: [Elemento] = []
    /// Elementos de `Revisar` verificados como huérfanos/restos/SDKs sin uso/zips descomprimidos/salidas antiguas de
    /// compilación, siempre recuperables desde la Papelera (`!sinPapelera`, nunca `Cuidado`). Solo entran en `aLimpiar`
    /// si el usuario activa `incluirOptIn`.
    var optInHuerfanos: [Elemento] = []
    /// Decisiones destructivas de usuario recuperables desde la Papelera (`!sinPapelera`, siempre `Revisar`, nunca `Cuidado`
    /// y nunca automáticas): apps sin uso (Word, PowerPoint, Zoom…), entornos pesados recreables (`codex-runtimes`), etc.
    /// Solo entran en `aLimpiar` si el usuario activa `incluirAgresivos`.
    var agresivos: [Elemento] = []
    /// Lo que no se marca nunca: Revisar y Cuidado (puede ser valioso o no se puede recuperar), también lo que marcaste
    /// tú si no puede ir a la Papelera.
    var nunca: [Elemento] = []
    /// Seguro, pero ahora no: algo lo usa, cambió hace poco, tiene algún aviso, no compensa o lo desmarcaste tú.
    var fuera: [Elemento] = []

    /// Lo de Revisar o Cuidado que no puede ir a la Papelera (un simulador, un comando como `docker image prune`, vaciar
    /// la Papelera): no se puede deshacer, así que nunca entra en «Liberar al máximo», ni marcado a mano. Se limpia con
    /// «Limpiar», cuya confirmación avisa aparte de lo que no pasa por la Papelera.
    static func sinPapelera(_ el: Elemento) -> Bool { el.riesgo != .seguro && el.accion.esIrreversible }

    /// Clasifica elementos de `Revisar` verificados como huérfanos (restos de apps desinstaladas, SDKs/herramientas sin usar,
    /// carpetas ya descomprimidas con zip verificado o salidas antiguas de compilación), estrictamente recuperables desde la
    /// Papelera (`!sinPapelera`) y nunca `Cuidado`, emuladores con datos ni archivos personales.
    static func esOptInHuerfano(_ el: Elemento) -> Bool {
        let esBorradoAPapelera: Bool = {
            if el.accion == .borrar { return true }
            if case .comando(let programa, _, _, _) = el.accion, programa == "/usr/bin/trash" { return true }
            return false
        }()
        guard el.riesgo == .revisar, esBorradoAPapelera, !sinPapelera(el),
              !el.contenido.esPersonal,
              !el.motivos.contains(where: { $0.nivel == .peligro }) else { return false }
        let nombre = el.nombre
        let rutas = el.rutas.map(\.path)
        // El entorno principal de Codex solo se comprime.
        if el.categoria == .apps { return false }
        if rutas.contains(where: { $0.contains("/.cache/codex-runtimes/") }) || nombre.hasPrefix("Entorno de Codex (") {
            return false
        }
        // Nunca incluir emuladores Android (AVD), sus datos ni sus snapshots.
        if rutas.contains(where: { $0.contains("/.android/avd/") }) { return false }

        switch el.categoria {
        case .restos:
            // Restos verificados de apps desinstaladas (y variantes antiguas como Antigravity IDE), nunca «Relocated Items».
            // Permitimos el aviso blando «Actividad reciente» porque el propio análisis confirmó que la app ya no existe
            // y la limpieza va siempre a la Papelera.
            let soloActividadReciente = el.avisos.allSatisfy { $0.etiqueta == "Actividad reciente" }
            return soloActividadReciente && !el.motivos.contains(where: { $0.etiqueta == "Actualización de macOS" })

        case .emuladores:
            // Solo SDKs/herramientas residuales o sin proyectos/dispositivos (nunca AVDs ni snapshots).
            return el.avisos.isEmpty && (
                nombre.hasPrefix("SDK de Android residual")
                || nombre.hasPrefix("Android platform-tools residual")
                || nombre == "Emulador de Android sin dispositivos"
                || nombre.hasPrefix("Herramientas de terminal del SDK de Android sin usar")
                || nombre.contains("sin proyectos con código nativo")
            )

        case .desarrollo:
            guard el.avisos.isEmpty else { return false }
            let rutasExactas = [
                "/.android/studio", "/.android-studio",
                "/.azure/bin", "/.azure",
                "/.config/manicode",
                "/.m2/wrapper",
                "/Library/Application Support/com.apple.container/kernels",
                "/.agentforge",
                "/.gemini/antigravity-cli",
                "/.codex/packages/app-server-daemon",
            ]
            if rutas.contains(where: { r in
                rutasExactas.contains(where: { r.hasSuffix($0) || r.contains($0 + "/") })
                || r.contains("/Library/Python/")
                || r.contains("/var/postgresql")
            }) {
                return true
            }
            return nombre.hasPrefix("Agente de Android Studio huérfano")
                || nombre.hasPrefix("Binarios huérfanos de Azure")
                || nombre.hasPrefix("Restos de Azure CLI")
                || nombre.hasPrefix("Binario agy antiguo duplicado")
                || nombre.hasPrefix("Antigravity CLI legacy")
                || nombre.hasPrefix("Restos de Codebuff / Freebuff")
                || nombre.hasPrefix("Distribuciones de Maven Wrapper")
                || nombre.hasPrefix("Kernels de Apple Container sin contenedores")
                || nombre.hasPrefix("Paquetes de usuario de Python ")
                || nombre.hasPrefix("Paquetes de pip para Python ")
                || nombre.hasPrefix("WAL y temporales huérfanos de AgentForge")
                || nombre.hasPrefix("Clúster vacío de postgresql")
                || nombre.hasPrefix("Servidor en segundo plano del codex de la terminal")
                || nombre.hasPrefix("Logs internos antiguos de Antigravity")
                || nombre.hasPrefix("Cursor Agent sin sesión iniciada")
                || nombre.hasPrefix("Exportaciones de sesiones de Codex")
                || nombre == "Repositorio de Maven"
                || nombre == "Caché de chrome-devtools-mcp"
                || nombre == "Caché de opencode"
                || nombre.hasPrefix("Programa de «")
                || nombre.contains("instalado con npm y sin configurar")
                || (nombre.hasPrefix("Node ") && nombre.contains("que no usa la terminal"))
                || (nombre.hasPrefix("Python ") && nombre.contains("de uv sin entornos"))

        case .herramientas, .cachesApps:
            guard el.avisos.isEmpty else { return false }
            return nombre.hasPrefix("Binario agy antiguo duplicado")
                || nombre.hasPrefix("Antigravity CLI legacy")
                || nombre.hasPrefix("Exportaciones de sesiones de Codex")

        case .proyectos:
            // Carpetas verificadas contra su .zip por CRC-32, instaladores ya descomprimidos en .runtime y salidas/versiones
            // anteriores de compilación (sin avisos ni contenido personal).
            guard el.avisos.isEmpty else { return false }
            return nombre.hasPrefix("Copia descomprimida de ")
                || nombre.hasPrefix("Instaladores ya descomprimidos en .runtime")
                || nombre.hasPrefix("Versión anterior de lo que publicaste:")
                || nombre.hasPrefix("Versión anterior de lo que compilaste:")
                || nombre.hasPrefix("Salidas de .NET de ")
                || nombre.hasPrefix("Salidas locales de compilación")

        case .instaladores:
            guard el.avisos.isEmpty else { return false }
            return nombre.hasSuffix("(copia de una compilación)")
                || el.motivos.contains(where: { $0.etiqueta == "Ya está instalada" })

        case .registros:
            guard el.avisos.isEmpty else { return false }
            return nombre.hasPrefix("Registros de Codex (") || nombre.hasPrefix("Registros antiguos de Codex (")

        case .sistema:
            guard el.avisos.isEmpty else { return false }
            return nombre.hasPrefix("Temporales de CommandCode (")

        default:
            return false
        }
    }

    /// Decisiones destructivas de usuario recuperables desde la Papelera (`!sinPapelera`, siempre `Revisar`, nunca `Cuidado`
    /// y nunca automáticas): apps sin uso (`.app` en «Sin uso», p. ej. Word, PowerPoint, Zoom), entornos pesados recreables
    /// (`codex-runtimes`, JDKs descargados por IDE, snapshots internos de OpenCode, recursos descargados de Zoom/Office,
    /// instaladores completos de macOS). Nunca incluye carpetas personales de usuario ni emuladores Android.
    static func esAgresivoDestructivo(_ el: Elemento) -> Bool {
        guard el.riesgo == .revisar, el.accion == .borrar, !el.retiraEntornoPrincipal, !sinPapelera(el),
              !el.contenido.esPersonal,
              !el.motivos.contains(where: { $0.nivel == .peligro }),
              !esOptInHuerfano(el) else { return false }
        let nombre = el.nombre
        let rutas = el.rutas.map(\.path)
        if rutas.contains(where: { $0.contains("/.android/avd/") }) { return false }

        switch el.categoria {
        case .apps:
            // Solo paquetes `.app` reales fuera de /System (p. ej. Word, PowerPoint, Zoom); nunca carpetas o archivos
            // personales de Documents/Desktop/Downloads.
            return !el.rutas.isEmpty && el.rutas.allSatisfy { Limpiador.esApp($0) && !$0.path.hasPrefix("/System/") }

        case .desarrollo:
            if rutas.contains(where: { $0.contains("/.cache/codex-runtimes/") }) || nombre.hasPrefix("Entorno de Codex (") {
                return true
            }
            if nombre.hasPrefix("Java ") && nombre.contains("descargado por el IDE") {
                return true
            }
            if nombre == "Snapshots internos de OpenCode" {
                return true
            }
            let recreablePorDescarga = el.costes.contains {
                if case .descarga = $0 { return true } else { return false }
            }
            return el.avisos.isEmpty && recreablePorDescarga && el.bytesLiberables >= 100_000_000

        case .cachesApps:
            guard el.avisos.isEmpty else { return false }
            return nombre.hasPrefix("Navegador interno de Zoom")
                || nombre == "Recursos descargados de Zoom"
                || nombre == "Complementos descargados de Office"

        case .instaladores:
            guard el.avisos.isEmpty else { return false }
            return el.motivos.contains(where: { $0.etiqueta == "Instalador de macOS" })

        default:
            return false
        }
    }

    static func calcular(_ elementos: [Elemento], bloqueos: [BloqueoDeApp] = []) -> PlanMaximo {
        var plan = PlanMaximo()
        plan.cerrarApps = bloqueos
        let bloqueados = Set(bloqueos.flatMap(\.elementos))
        for el in elementos {
            if el.desmarcadoAMano || el.retiraEntornoPrincipal {
                plan.fuera.append(el)
                continue
            } else if el.seleccionado && !el.marcable && !sinPapelera(el) {
                plan.aMano.append(el)
            } else if el.riesgo != .seguro {
                plan.nunca.append(el)
            } else if el.marcable && !el.abiertoAhora && el.avisos.isEmpty && el.accion != .vaciarPapelera {
                // Quitar la copia local de iCloud no borra nada, pero cuesta volver a descargarlo: va con lo que cuesta.
                // Compactar git tampoco borra nada (no poda) ni cuesta descargas: va con comprimir y unir. Ni compactar una
                // base SQLite (VACUUM).
                if (el.accion.noBorraNada && !el.accion.quitaDescarga) || el.accion.compactaGit || el.accion.compactaBase {
                    plan.sinBorrar.append(el)
                } else if el.nivel == .normal {
                    plan.regenera.append(el)
                } else if el.nivel == .maximo {
                    plan.cuesta.append(el)
                } else {
                    plan.fuera.append(el)
                }
            } else if !bloqueados.contains(el.id) {
                plan.fuera.append(el)
            }

            // Bloques opt-in dedicados (siempre `Revisar` recuperables desde la Papelera; nunca `Cuidado` ni `sinPapelera`).
            // `plan.nunca` conserva todos los elementos no-Seguro (salvo `aMano`) para mantener 100 % compatibilidad.
            if !el.abiertoAhora && !el.seleccionado && !ArchivosMaximo.esResultado(el) {
                if esOptInHuerfano(el) {
                    plan.optInHuerfanos.append(el)
                } else if esAgresivoDestructivo(el) {
                    plan.agresivos.append(el)
                }
            }
        }
        let porTamano = { (a: Elemento, b: Elemento) in a.bytesLiberables > b.bytesLiberables }
        plan.regenera.sort(by: porTamano)
        plan.sinBorrar.sort(by: porTamano)
        plan.cuesta.sort(by: porTamano)
        plan.aMano.sort(by: porTamano)
        plan.optInHuerfanos.sort(by: porTamano)
        plan.agresivos.sort(by: porTamano)
        plan.nunca.sort(by: porTamano)
        plan.fuera.sort(by: porTamano)
        return plan
    }

    /// Lo que se limpiaría: lo que se regenera, siempre; lo demás según lo que se elija. Deduplica por `id` por si un
    /// elemento aparece a la vez en `aMano` y en `optInHuerfanos`/`agresivos`.
    func aLimpiar(sinBorrar conSinBorrar: Bool = true, cuesta conCoste: Bool = true, aMano conAMano: Bool = true,
                  incluirOptIn: Bool = false, incluirAgresivos: Bool = false) -> [Elemento] {
        var r: [Elemento] = []
        var vistos = Set<Elemento.ID>()
        func agregar(_ lista: [Elemento]) {
            for el in lista where vistos.insert(el.id).inserted {
                r.append(el)
            }
        }
        agregar(regenera)
        if conSinBorrar { agregar(sinBorrar) }
        if conCoste { agregar(cuesta) }
        if conAMano { agregar(aMano) }
        if incluirOptIn { agregar(optInHuerfanos) }
        if incluirAgresivos { agregar(agresivos) }
        return r
    }

    /// Lo que cuesta liberar esos elementos, en frases cortas y juntando lo repetido («Gradle vuelve a descargar unos
    /// 1,7 GB…»), para decirlo antes de hacerlo.
    static func costes(_ elementos: [Elemento]) -> [String] {
        var descargas: [(quien: String, bytes: Int64)] = []
        var proyectos: [String] = []
        var arranque = false
        var actualizar: [String] = []
        var procesador = false
        var git = false
        var apps = false
        var salidas: [String] = []
        for el in elementos {
            if el.accion.comprimeApps { apps = true }
            if el.accion.compactaGit { git = true }
            for c in el.costes {
                switch c {
                case .descarga(let bytes):
                    let quien = el.dueno ?? el.nombre
                    if let i = descargas.firstIndex(where: { $0.quien == quien }) { descargas[i].bytes += bytes } else { descargas.append((quien, bytes)) }
                case .recompilacion(let proyecto): if !proyectos.contains(proyecto) { proyectos.append(proyecto) }
                case .arranqueEnFrio: arranque = true
                case .seDeshaceAlActualizar(let app): if !actualizar.contains(app) { actualizar.append(app) }
                case .tiempoCPU: procesador = true
                case .borraSalidas(let proyecto): if !salidas.contains(proyecto) { salidas.append(proyecto) }
                }
            }
        }
        var r: [String] = []
        if !descargas.isEmpty {
            let total = descargas.reduce(Int64(0)) { $0 + $1.bytes }
            let partes = descargas.sorted { $0.bytes > $1.bytes }.map { $0.bytes > 0 ? "\($0.quien) (\(Formato.bytes($0.bytes)))" : $0.quien }
            r.append(total > 0
                ? "Se vuelven a descargar unos \(Formato.bytes(total)) cuando hagan falta (necesita internet): \(Formato.listaCorta(partes, maximo: 4))."
                : "Se vuelven a descargar las dependencias de \(Formato.listaCorta(partes, maximo: 4)) cuando hagan falta (necesita internet).")
        }
        if !proyectos.isEmpty {
            r.append("La próxima compilación de \(Formato.listaCorta(proyectos, maximo: 4)) se hace desde cero (más lenta).")
        }
        if !salidas.isEmpty {
            r.append("De \(Formato.listaCorta(salidas, maximo: 4)) se borra también lo que entregas (APK, AAB, dist…) y los informes y resultados de pruebas: se vuelven a crear al compilar o al pasar las pruebas, pero los informes de pruebas pasadas no vuelven.")
        }
        if arranque {
            r.append("El emulador arranca en frío la próxima vez (uno o dos minutos más) y, si usas Quick Boot, vuelve a guardar su arranque rápido al cerrarse.")
        }
        if !actualizar.isEmpty {
            r.append("\(Formato.listaCorta(actualizar)) \(actualizar.count == 1 ? "vuelve" : "vuelven") a ocupar lo mismo al actualizarse.")
        }
        if procesador {
            // Comprimir y unir miran si se pidió detener entre un grupo de archivos y otro; git gc, una vez empezado, no.
            r.append(git
                ? "Comprimir, unir copias y compactar historiales gastan un rato de procesador. Comprimir y unir los puedes detener cuando quieras (termino el grupo de archivos que tenga entre manos); git, una vez empieza con un historial, lo termina (o lo corto a los 30 minutos)."
                : "Comprimir y unir copias gastan un rato de procesador; lo puedes detener cuando quieras (termino el grupo de archivos que tenga entre manos).")
        }
        if elementos.contains(where: \.accion.compactaBase) {
            r.append("Compactar una base de datos tarda un rato de procesador y, una vez empieza, la termino (o la corto a los 15 minutos). Antes guardo un clon de la base y, si SQLite no la da por buena después, la dejo como estaba.")
        }
        if apps {
            r.append("Para comprimir apps, macOS tiene que dejar a LimpiadorMac modificarlas (Ajustes › Privacidad y seguridad › Gestión de apps); si no lo deja, no toco ninguna y te digo cómo activarlo. Solo se comprimen cerradas.")
        }
        return r
    }

    /// Alguno de esos elementos borra salidas de compilación (lo que entregas, informes…): entonces no se puede decir que
    /// «no se pierde nada».
    static func borraSalidas(_ elementos: [Elemento]) -> Bool {
        elementos.contains { el in el.costes.contains { if case .borraSalidas = $0 { return true } else { return false } } }
    }

    /// Lo limpiado que vuelve a crecer con el uso, para decirlo en el resultado.
    static func volveraACrecer(_ elementos: [Elemento]) -> [String] {
        var r: [String] = []
        func agregar(_ s: String) { if !r.contains(s) { r.append(s) } }
        if elementos.contains(where: \.accion.comprimeApps) { agregar("las apps que comprimí (al actualizarse)") }
        if elementos.contains(where: \.accion.quitaDescarga) { agregar("los archivos de iCloud que vuelvas a abrir (se descargan)") }
        for el in elementos where !el.accion.noBorraNada {
            if el.costes.contains(.arranqueEnFrio) { agregar("el arranque rápido del emulador (al cerrarlo, si usas Quick Boot)") }
            switch el.categoria {
            case .proyectos where el.accion == .borrar && el.nombre.hasPrefix("Intermedios de compilación"):
                agregar("los intermedios de compilación (al compilar)")
            case .proyectos where el.accion == .borrar:
                agregar("las dependencias y lo que generan tus proyectos (al instalarlas o al compilar)")
            case .desarrollo where el.dueno == "Gradle": agregar("las cachés de Gradle (al compilar)")
            case .desarrollo: agregar("las cachés de tus herramientas de desarrollo (al usarlas)")
            case .cachesApps: agregar("las cachés de las apps (al usarlas)")
            case .sistema: agregar("los temporales de macOS y de tus programas")
            default: break
            }
        }
        return r
    }
}
