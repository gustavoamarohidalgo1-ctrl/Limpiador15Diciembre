import AppKit
import Foundation
import SwiftUI

extension CierreDeApps {
    /// La misma política que en la vista previa, con una captura nueva justo
    /// antes del cierre. Solo se usa ⌘Q sobre instancias identificadas.
    @MainActor
    static func solicitarCierreVerificado(_ bundleID: String, procesos: Procesos,
                                         permiso: PermisoCierreSesion? = nil) -> (encontradas: Int, pids: [pid_t]) {
        let id = bundleID.lowercased()
        let proteccion = ProteccionAgentes(procesos)
        let abiertas = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.bundleIdentifier?.lowercased() == id
        }
        let actuales = Set(abiertas.map(\.processIdentifier))
        // Si cambia una instancia autorizada, no se permite volver a la vía automática.
        let autorizado = permiso?.vigente(id, procesos: procesos, actuales: actuales)
            ?? proteccion.permiteCerrar(id, captura: procesos, actuales: actuales)
        guard autorizado else {
            return (abiertas.count, [])
        }
        return (abiertas.count, abiertas.filter { $0.terminate() }.map(\.processIdentifier))
    }
}

/// Estrategia para purgar el índice purgable de Spotlight durante «Liberar al máximo».
enum ModoSpotlightMaximo: String, CaseIterable, Identifiable, Sendable {
    case noTocar
    case conservadorU3
    case completoU4

    var id: String { rawValue }

    var titulo: String {
        switch self {
        case .noTocar: return "No tocar"
        case .conservadorU3: return "Conservador (U3, sin reindexar)"
        case .completoU4: return "Completo (U4, reindexa 1–4 h)"
        }
    }
}

/// Configuración explícita y completa de una ejecución unificada de «Liberar al máximo».
struct OpcionesMaximo: Sendable {
    var elementosUsuario: [Elemento]
    var appsACerrar: [BloqueoDeApp]
    var nivelesApps: Set<NivelMarcado>
    var bloqueoGradle: BloqueoDeGradle?
    var activarEscudoBrave: Bool
    var activarGuardianAutoCerrar: Bool
    var purgarMobileAssetU4: Bool
    var bytesMobileAssetU4: Int64
    var purgarFSPurgeableU3: Bool
    var bytesFSPurgeableU3: Int64
    var modoSpotlight: ModoSpotlightMaximo
    var bytesSpotlightU3: Int64
    var bytesSpotlightU4: Int64
    var reconstruirCoreSpotlight: Bool
    var accionesRoot: [DatosDelSistema.AccionSistema]
    var limpiarServiciosHuerfanos: Bool
    var optimizarAppsRoot: Bool
    var optimizarCLT: Bool
    var desactivarSleepimage: Bool
    var appsAprobadas: [String] = []
    var serviciosAprobados: [String] = []
    var conservarInstalaciones = true
    var archivoSIGA: ArchivoSIGA.Plan? = nil
    /// Queda fijado al confirmar. Cambiar las preferencias después no amplía el lote.
    var objetivo: Int64 = LoteMaximo.objetivo
    var cierresDeSesion = CierresDeSesion()
}

/// Resultado estructurado de cada fase del pipeline de 7 fases de `OrquestadorMaximo`.
struct ResultadoFaseMaximo: Identifiable, Sendable {
    let id = UUID()
    let titulo: String
    let icono: String
    let exito: Bool
    let omitido: Bool
    let liberado: Int64
    let detalle: String
}

/// Resumen final de una ejecución de `OrquestadorMaximo`, con medición real en disco y notas honestas de rebote.
struct ResumenEjecucionMaximo: Sendable {
    let libreAntes: Int64
    let libreDespues: Int64
    let liberadoReal: Int64
    let fases: [ResultadoFaseMaximo]
    let appsReabiertas: [String]
    let appsNoCerradas: [String]
    let notasRebote: [String]
    let detenido: Bool
    var archivoSIGA: ArchivoSIGA.Resultado? = nil
    var objetivo: Int64 = LoteMaximo.objetivo
    var paradaPorObjetivo = false
    var medicionValida = true
    var volumenNoVerificado: Bool { !medicionValida }
    var objetivoAlcanzado: Bool { medicionValida && objetivo > 0 && libreDespues >= objetivo }
}

/// La raíz identifica el volumen de arranque durante toda la ejecución. Una URL
/// nueva evita reutilizar el valor en caché. Nunca se incluye el espacio purgable.
struct LecturaDiscoMaximo: Sendable {
    let volumen: String
    let libre: Int64

    static func actual() -> Self? {
        let raiz = URL(fileURLWithPath: "/")
        guard let datos = try? raiz.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeAvailableCapacityKey]),
              let volumen = datos.volumeUUIDString, !volumen.isEmpty,
              let libre = datos.volumeAvailableCapacity, libre >= 0 else { return nil }
        return Self(volumen: volumen, libre: Int64(libre))
    }

    func comparable(_ otra: Self?) -> Int64? {
        guard !volumen.isEmpty, libre >= 0, let otra, otra.volumen == volumen, otra.libre >= 0 else { return nil }
        return otra.libre
    }

    func estabilizar(leer: () -> Self? = Self.actual,
                     esperar: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> Int64? {
        var valida = true
        let bytes = Medidor.estabilizar(leer: {
            guard valida, let libres = comparable(leer()) else {
                valida = false
                return 0
            }
            return libres
        }, esperar: esperar)
        return valida ? bytes : nil
    }
}

/// Una vez alcanzada la meta se termina el lote, aunque la reapertura vuelva
/// a ocupar espacio. Nunca se autoriza una segunda pasada de forma implícita.
struct ControlMetaMaximo: Sendable {
    enum Parada: Equatable, Sendable {
        case objetivo, cancelacion, volumen

        var detalle: String {
            switch self {
            case .objetivo: return "Se alcanzó la meta de espacio libre. Se omitieron las acciones restantes."
            case .cancelacion: return "Omitido porque pediste detener la ejecución."
            case .volumen: return "Se omitieron las acciones restantes porque no pude verificar el espacio del volumen inicial."
            }
        }
    }

    let inicial: LecturaDiscoMaximo?
    let objetivo: Int64
    private(set) var parada: Parada?

    init(inicial: LecturaDiscoMaximo?, objetivo: Int64) {
        self.inicial = inicial
        self.objetivo = objetivo
        comprobar(cancelado: false, leer: { inicial })
    }

    @discardableResult
    mutating func comprobar(cancelado: Bool, leer: () -> LecturaDiscoMaximo? = LecturaDiscoMaximo.actual) -> Parada? {
        if let parada { return parada }
        if cancelado {
            parada = .cancelacion
        } else if objetivo > 0, let libre = inicial?.comparable(leer()) {
            if libre >= objetivo { parada = .objetivo }
        } else {
            parada = .volumen
        }
        return parada
    }
}

/// El lote conserva el orden de Limpiador. Los borrados seguros con ahorro
/// condicionado por APFS y las uniones de SIGA se revisan en bloque.
struct ControlLoteMaximo: Sendable {
    private(set) var meta: ControlMetaMaximo
    private let hayParejas: Bool
    private(set) var inicioCompresion = false
    private(set) var inicioUsuario = false
    private var grupo: Grupo?
    private enum Grupo: Sendable { case borrados, siga }

    init(meta: ControlMetaMaximo, elementos: [Elemento]) {
        self.meta = meta
        hayParejas = elementos.contains(where: \.soloEnConjuntoAPFS)
    }

    mutating func continuar(_ el: Elemento, leer: () -> LecturaDiscoMaximo? = LecturaDiscoMaximo.actual) -> Bool {
        guard meta.parada == nil else { return false }
        let siguiente: Grupo?
        if hayParejas && el.riesgo == .seguro && !el.accion.noBorraNada && el.accion.lineaDeComando == nil
            && el.accion != .vaciarPapelera {
            siguiente = .borrados
        } else if !el.originalesSIGA.isEmpty {
            siguiente = .siga
        } else {
            siguiente = nil
        }
        if siguiente == nil || siguiente != grupo {
            guard meta.comprobar(cancelado: false, leer: leer) == nil else { return false }
        }
        grupo = siguiente
        if el.accion.comprime || el.accion.une { inicioCompresion = true } else { inicioUsuario = true }
        return true
    }
}

/// Orquestador unificado y determinista en 7 fases para «Liberar al máximo» (v3.8.0):
/// 1. Cierre suave de apps bloqueantes (⌘Q, nunca forceTerminate) y daemons ociosos de Gradle (SIGTERM).
/// 2. Limpieza de usuario (`uid 501`) + reconstrucción opcional de CoreSpotlight (sin contraseña).
/// 3. Compresión APFS LZFSE y clones CoW (combinada en una única pasada atómica con Fase 2 en `Limpiador.limpiar`).
/// 4. Escudos preventivos (Brave `DiskCacheSize = 256 MiB` con Brave cerrada + Guardián automático al cerrar apps).
/// 5. Purga selectiva `CacheDelete` (`uid 501`, 0 contraseñas): MobileAsset U4, fspurgeable U3, Spotlight U3/U4.
/// 6. Una única llamada `--maximo-root` (máx. 1 contraseña) cuando hay acciones de administrador.
/// 7. Reapertura garantizada de las apps cerradas + estabilización real en disco + resumen honesto.
@MainActor
final class OrquestadorMaximo: ObservableObject {
    static let compartido = OrquestadorMaximo()

    @Published private(set) var enMarcha = false
    @Published private(set) var deteniendo = false
    @Published private(set) var faseActual = 0
    @Published private(set) var totalFases = 7
    @Published private(set) var progreso: Double = 0
    @Published private(set) var mensaje = ""
    @Published private(set) var detalle = ""
    @Published private(set) var fasesCompletadas: [ResultadoFaseMaximo] = []
    @Published private(set) var resumen: ResumenEjecucionMaximo? = nil

    private let cancelacion = Cancelacion()

    private init() {}

    /// Detiene la ejecución de forma segura: termina la operación atómica en curso, reabre las apps cerradas y publica
    /// el resumen parcial.
    func detener() {
        guard enMarcha else { return }
        deteniendo = true
        mensaje = "Deteniendo de forma segura…"
        detalle = "Termino el paso en curso y reabro las apps que se cerraron."
        cancelacion.pedir()
    }

    /// Limpia el resumen publicado para preparar una nueva configuración en la hoja.
    func limpiarResumen() {
        guard !enMarcha else { return }
        resumen = nil
        fasesCompletadas = []
        faseActual = 0
        progreso = 0
        mensaje = ""
        detalle = ""
    }

    /// Ejecuta el pipeline determinista de 7 fases con exclusión mutua respecto a `Almacen` y `EstadoSistema`.
    func ejecutar(_ opciones: OpcionesMaximo, almacen: Almacen) {
        guard !enMarcha, !almacen.ocupado else { return }

        enMarcha = true
        deteniendo = false
        faseActual = 1
        totalFases = 7
        progreso = 0
        mensaje = "Preparando «Liberar al máximo»…"
        detalle = ""
        fasesCompletadas = []
        resumen = nil
        cancelacion.reiniciar()

        let inicio = ControlMetaMaximo(inicial: LecturaDiscoMaximo.actual(), objetivo: opciones.objetivo)
        let libreAntes = inicio.inicial?.libre ?? 0
        let elementosAlmacen = almacen.elementos
        let indice = almacen.indice
        let reservasSIGA = ReservasMaximo(raices: opciones.archivoSIGA?.raices ?? [])
        let raicesConRestos = (indice?.raicesConRestos ?? []).filter { !reservasSIGA.afecta($0) }
        let guardianAutoAntes = GuardianDisco.compartido.autoAlCerrarApps
        let pausarGuardian = inicio.parada == nil && guardianAutoAntes && !opciones.appsACerrar.isEmpty
        if pausarGuardian {
            // Evita que GuardianDisco dispare limpieza paralela al recibir el cierre de apps de la Fase 1.
            GuardianDisco.compartido.autoAlCerrarApps = false
        }
        let cancelacion = self.cancelacion

        Task { @MainActor [weak self] in
            var control = inicio
            var appsParaReabrir: [(nombre: String, url: URL)] = []
            var appsNoCerradas: [String] = []
            var appsReabiertasYa = false
            var guardianRestaurado = false
            var guardianObjetivo = guardianAutoAntes
            var resultadoLimpiador: ResultadoLimpieza? = nil
            var resultadoSIGA: ArchivoSIGA.Resultado?
            var falloSIGA: String?
            var coreSpotlightReconstruido = false
            var fspurgeablePurgado = false
            var mobileAssetPurgado = false
            var spotlightCompletoEjecutado = false
            var sleepimageDesactivadoEnEjecucion = false
            var fases: [ResultadoFaseMaximo] = []

            // Garantía incondicional: aunque se cancele o la tarea termine antes de tiempo, siempre se reabren las apps
            // cerradas y se restaura el estado del Guardián y de `enMarcha`.
            defer {
                if pausarGuardian && !guardianRestaurado {
                    GuardianDisco.compartido.autoAlCerrarApps = guardianObjetivo
                }
                if !appsReabiertasYa && !appsParaReabrir.isEmpty {
                    Self.reabrirAppsSinEsperar(appsParaReabrir)
                }
                self?.enMarcha = false
                self?.deteniendo = false
            }

            @MainActor func registrarFase(_ fase: ResultadoFaseMaximo) {
                fases.append(fase)
                self?.fasesCompletadas = fases
            }

            func comprobar() -> ControlMetaMaximo.Parada? {
                control.comprobar(cancelado: cancelacion.pedido)
            }

            @MainActor func omitir(_ titulo: String, _ icono: String, por motivo: ControlMetaMaximo.Parada) {
                registrarFase(ResultadoFaseMaximo(titulo: titulo, icono: icono,
                    exito: motivo == .objetivo, omitido: true, liberado: 0, detalle: motivo.detalle))
            }

            // Lote deduplicado por Elemento.ID (las versiones desbloqueadas tras cierre reemplazan las anteriores).
            var loteUsuario: [Elemento] = []
            var indicePorID: [Elemento.ID: Int] = [:]
            func agregarALote(_ lista: [Elemento], reemplazar: Bool = false) {
                for el in lista {
                    if reservasSIGA.interfiereConArchivo(el) || (opciones.conservarInstalaciones && el.retiraDependenciasNode) { continue }
                    if let idx = indicePorID[el.id] {
                        if reemplazar { loteUsuario[idx] = el }
                    } else {
                        indicePorID[el.id] = loteUsuario.count
                        loteUsuario.append(el)
                    }
                }
            }
            agregarALote(opciones.elementosUsuario)

            // =========================================================================
            // FASE 1: Cierres confirmados de apps, procesos de proyecto y Gradle
            // =========================================================================
            self?.faseActual = 1
            self?.progreso = 0.02
            self?.mensaje = "Fase 1/7 · Cierre de apps y procesos"

            let bundlePropio = Bundle.main.bundleIdentifier?.lowercased()
            let appsElegibles = opciones.appsACerrar.filter { b in
                let id = b.bundleID.lowercased()
                return !CierreDeApps.nunca.contains(id) && id != bundlePropio
            }
            let sesion = opciones.cierresDeSesion
            let hayGradleOcioso = opciones.bloqueoGradle.map { !$0.compilando } ?? false

            if let parada = comprobar() {
                omitir("Cierre de apps y procesos", "macwindow.badge.minus", por: parada)
            } else if !appsElegibles.isEmpty || hayGradleOcioso || !sesion.proyectos.isEmpty {
                var notasProyectos: [String] = []
                var falloProyecto = false
                var cerradasNombres: [String] = []
                var protegidas: [String] = []
                var elementosDesbloqueadosApps = 0
                var notaGradle: String? = nil

                for (idx, bloqueo) in appsElegibles.enumerated() {
                    if comprobar() != nil { break }
                    self?.detalle = "Cerrando \(bloqueo.nombre) (como ⌘Q)…"
                    self?.progreso = 0.02 + 0.08 * (Double(idx) / Double(max(appsElegibles.count, 1)))

                    let idsApp = Set(bloqueo.elementos)
                    let listaApp = elementosAlmacen.filter {
                        idsApp.contains($0.id) && opciones.nivelesApps.contains($0.nivel) && !$0.desmarcadoAMano
                    }

                    guard !listaApp.isEmpty else { continue }
                    let (cache, actual) = await Task.detached(priority: .userInitiated) {
                        let previa = CacheTrasCierre.preparar(listaApp, bundleID: bloqueo.bundleID,
                                                              cancelado: { cancelacion.pedido })
                        // La captura de procesos sigue siendo lo último antes de pedir el cierre.
                        return (previa, Procesos.capturar())
                    }.value
                    guard comprobar() == nil else { break }
                    let permiso = sesion.activas.first { $0.bloqueo.id == bloqueo.id }
                    guard actual.fiable, (permiso.map { idsApp.isSubset(of: $0.bloqueo.elementos) }
                        ?? !ProteccionAgentes(actual).impideCerrar(bloqueo.bundleID)) else {
                        appsNoCerradas.append(bloqueo.nombre)
                        protegidas.append(bloqueo.nombre)
                        continue
                    }
                    guard let vigente = CierreDeApps.bloqueos(listaApp, actual).first(where: { $0.id == bloqueo.id }) else {
                        agregarALote(listaApp.filter { actual.quienUsa($0) == nil }, reemplazar: true)
                        continue
                    }
                    // Antes de pedir el cierre, reservar una ruta de reapertura
                    // compatible con la instancia que se mostró al confirmar.
                    guard let url = vigente.url ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bloqueo.bundleID),
                          bloqueo.url.map({ $0.standardizedFileURL == url.standardizedFileURL }) ?? true else {
                        appsNoCerradas.append(bloqueo.nombre)
                        continue
                    }
                    let peticion = CierreDeApps.solicitarCierreVerificado(bloqueo.bundleID, procesos: actual, permiso: permiso)
                    if peticion.encontradas > 0 && peticion.pids.isEmpty {
                        appsNoCerradas.append(bloqueo.nombre)
                        continue
                    }

                    if !peticion.pids.isEmpty {
                        let pids = peticion.pids
                        let cerro = await Task.detached(priority: .userInitiated) {
                            CierreDeApps.esperarCierre(pids, maximo: 20)
                        }.value
                        guard cerro && peticion.pids.count == peticion.encontradas else {
                            appsNoCerradas.append(bloqueo.nombre)
                            continue
                        }
                        appsParaReabrir.append((nombre: bloqueo.nombre, url: url))
                        cerradasNombres.append(bloqueo.nombre)
                    }

                    guard comprobar() == nil else { break }
                    self?.detalle = "Esperando a que \(bloqueo.nombre) suelte sus archivos…"
                    let desbloqueada = await Task.detached(priority: .userInitiated) { () -> [Elemento] in
                        let trasCerrar = CierreDeApps.esperarQueSuelte(listaApp)
                        let libres = listaApp.filter { trasCerrar.fiable && trasCerrar.quienUsa($0) == nil }
                        guard let cache, !peticion.pids.isEmpty else { return libres }
                        return libres.compactMap { cache.ajustar($0, procesos: trasCerrar, cancelado: { cancelacion.pedido }) }
                    }.value
                    elementosDesbloqueadosApps += desbloqueada.count
                    agregarALote(desbloqueada, reemplazar: true)
                }

                for bloqueo in sesion.proyectos {
                    guard comprobar() == nil else { break }
                    self?.detalle = "Deteniendo \(bloqueo.descripcion) en \(bloqueo.nombre)…"
                    let ids = Set(bloqueo.elementos)
                    let elegidos = elementosAlmacen.filter {
                        ids.contains($0.id) && opciones.nivelesApps.contains($0.nivel)
                            && !$0.desmarcadoAMano && !(opciones.conservarInstalaciones && $0.retiraDependenciasNode)
                            && !reservasSIGA.interfiereConArchivo($0)
                    }
                    guard !ids.isEmpty, elegidos.count == ids.count else {
                        notasProyectos.append("La selección de \(bloqueo.nombre) cambió. Se omitió el cierre.")
                        falloProyecto = true
                        continue
                    }
                    let resultado = await Task.detached(priority: .userInitiated) {
                        CierreProyectoMaximo.detener(bloqueo, elementos: elegidos, cancelado: { cancelacion.pedido })
                    }.value
                    notasProyectos.append(resultado.detalle)
                    if !resultado.exito { falloProyecto = true }
                    agregarALote(resultado.libres.filter { ids.contains($0.id) }, reemplazar: true)
                }

                if let bg = opciones.bloqueoGradle, !bg.compilando, comprobar() == nil {
                    self?.detalle = "Deteniendo daemons ociosos de Gradle (SIGTERM)…"
                    self?.progreso = 0.10
                    let idsGradle = Set(bg.elementos)
                    let listaGradle = elementosAlmacen.filter {
                        idsGradle.contains($0.id) && opciones.nivelesApps.contains($0.nivel) && !$0.desmarcadoAMano
                    }
                    let pidsGradle = bg.pids
                    let resGradle = await Task.detached(priority: .userInitiated) { () -> (ok: Bool, lista: [Elemento], motivo: String) in
                        let pActual = Procesos.capturar()
                        guard !listaGradle.isEmpty, pActual.fiable, !cancelacion.pedido,
                              Set(pidsGradle) == Set(pActual.pidsGradleDaemon) else {
                            return (false, [], "Cambió el estado de Gradle. Se conservaron sus cachés.")
                        }
                        if pActual.gradleCompilando || !TrabajoAndroid(pActual).pids.isDisjoint(with: pidsGradle) {
                            return (false, [], "Gradle empezó una compilación activa; no se detuvo ni se tocaron sus cachés.")
                        }
                        guard CierreDeGradle.detenerDaemons(pidsGradle, captura: pActual) else {
                            return (false, [], "Gradle no se detuvo en 12 s; sus cachés se dejaron intactas.")
                        }
                        let trasDetener = CierreDeApps.esperarQueSuelte(listaGradle, maximo: 8)
                        let listaFinal = listaGradle.filter {
                            trasDetener.fiable && !trasDetener.gradleCompilando && trasDetener.quienUsa($0) == nil
                        }
                        return (true, listaFinal, "Daemons de Gradle detenidos (\(listaFinal.count) elementos desbloqueados).")
                    }.value
                    notaGradle = resGradle.motivo
                    if resGradle.ok {
                        agregarALote(resGradle.lista, reemplazar: true)
                    }
                }

                var partesFase1: [String] = []
                if !cerradasNombres.isEmpty {
                    partesFase1.append("Cerradas suavemente: \(Formato.lista(cerradasNombres)) (\(elementosDesbloqueadosApps) elementos desbloqueados).")
                }
                if !protegidas.isEmpty {
                    partesFase1.append("Conservé abiertas \(Formato.lista(protegidas)) por tareas activas o porque no pude comprobar su actividad.")
                }
                let otras = appsNoCerradas.filter { !protegidas.contains($0) }
                if !otras.isEmpty {
                    partesFase1.append("No se cerraron (no se tocaron): \(Formato.lista(otras)).")
                }
                partesFase1.append(contentsOf: notasProyectos)
                if let notaGradle {
                    partesFase1.append(notaGradle)
                }
                if let parada = control.parada { partesFase1.append(parada.detalle) }
                if partesFase1.isEmpty {
                    partesFase1.append(cancelacion.pedido ? "Cancelado antes de cerrar apps." : "Las apps seleccionadas ya estaban cerradas.")
                }
                registrarFase(ResultadoFaseMaximo(
                    titulo: "Cierre de apps y procesos",
                    icono: "macwindow.badge.minus",
                    exito: appsNoCerradas.isEmpty && !falloProyecto && !cancelacion.pedido && control.parada != .volumen,
                    omitido: false,
                    liberado: 0,
                    detalle: partesFase1.joined(separator: " ")
                ))
            } else {
                registrarFase(ResultadoFaseMaximo(
                    titulo: "Cierre de apps y procesos",
                    icono: "macwindow.badge.minus",
                    exito: true,
                    omitido: true,
                    liberado: 0,
                    detalle: "No había apps bloqueantes ni daemons ociosos de Gradle que cerrar."
                ))
            }

            // =========================================================================
            // FASES 2 y 3 (combinadas en Limpiador.limpiar + CoreSpotlight uid 501)
            // Limpieza de usuario (borrado/Papelera/comandos) + Compresión APFS LZFSE y Clones CoW
            // =========================================================================
            self?.faseActual = 2
            self?.progreso = 0.12
            self?.mensaje = "Fase 2/7 · Limpieza de usuario y CoreSpotlight"
            self?.detalle = ""

            // Una app puede reabrirse mientras se cierra otra. Revalidar todo el lote
            // y las parejas APFS con una sola captura, sin ampliar la autorización.
            if !loteUsuario.isEmpty, comprobar() == nil {
                self?.detalle = "Verificando qué archivos quedaron libres…"
                let confirmados = loteUsuario
                loteUsuario = await Task.detached(priority: .userInitiated) {
                    CierresDeSesion.revalidar(confirmados, procesos: Procesos.capturar(), indice: indice)
                }.value
                let omitidos = confirmados.count - loteUsuario.count
                if omitidos > 0 {
                    registrarFase(ResultadoFaseMaximo(titulo: "Verificación tras el cierre", icono: "shield",
                        exito: false, omitido: true, liberado: 0,
                        detalle: "Se omitieron \(omitidos) elementos cuyo uso o ahorro no se pudo verificar."))
                }
            }
            let tieneBorradoOComando = loteUsuario.contains { !$0.accion.noBorraNada || $0.accion.quitaDescarga }
            let tieneCompresionOClon = loteUsuario.contains { $0.accion.comprime || $0.accion.une }

            if let parada = comprobar() {
                omitir("Limpieza de usuario y CoreSpotlight", "sparkles", por: parada)
                omitir("Compresión APFS (LZFSE) y clones CoW", "rectangle.compress.vertical", por: parada)
            } else {
                // Antes del borrado general y con el mismo inventario que se mostró en la hoja.
                // Si falla, las demás operaciones siguen excluyendo las raíces reservadas.
                if let plan = opciones.archivoSIGA {
                    self?.detalle = "Verificando las pruebas temporales de SIGA…"
                    do {
                        guard indice?.archivoSIGA == plan,
                              !elementosAlmacen.contains(where: { $0.desmarcadoAMano && reservasSIGA.interfiereConArchivo($0) }) else {
                            throw CocoaError(.userCancelled)
                        }
                        resultadoSIGA = try await Task.detached(priority: .userInitiated) { [weak self] in
                            let orq = self
                            return try ArchivoSIGA.ejecutar(plan, cancelado: { cancelacion.pedido }) { mensaje in
                                Task { @MainActor [weak orq] in
                                    guard let orq, orq.enMarcha, !orq.deteniendo, orq.faseActual == 2 else { return }
                                    orq.detalle = mensaje
                                }
                            }
                        }.value
                    } catch {
                        falloSIGA = cancelacion.pedido ? "Se detuvo el archivo de SIGA." : "SIGA · \(error.localizedDescription)"
                    }
                }
                var inicioCompresion = false
                var inicioUsuario = false
                if !loteUsuario.isEmpty && comprobar() == nil {
                    let loteParaEjecutar = loteUsuario
                    let (res, estado) = await Task.detached(priority: .userInitiated) { [weak self, control] in
                        let orqRef = self
                        var seguimiento = ControlLoteMaximo(meta: control, elementos: loteParaEjecutar)
                        let resultado = Limpiador.limpiar(
                            loteParaEjecutar,
                            modo: .definitivo,
                            maximo: true,
                            raicesConRestos: raicesConRestos,
                            progreso: { fraccion, msg in
                                let low = msg.lowercased()
                                let esCompresion = low.hasPrefix("comprimir") || low.hasPrefix("unir")
                                Task { @MainActor [weak orqRef] in
                                    guard let orq = orqRef, orq.enMarcha, !orq.deteniendo,
                                          (2...3).contains(orq.faseActual) else { return }
                                    if esCompresion && orq.faseActual < 3 {
                                        orq.faseActual = 3
                                        orq.mensaje = "Fase 3/7 · Compresión APFS (LZFSE) y clones CoW"
                                    }
                                    orq.progreso = 0.12 + min(max(fraccion, 0), 1) * 0.34
                                    orq.detalle = msg
                                }
                            },
                            cancelado: { cancelacion.pedido },
                            continuarMaximo: { seguimiento.continuar($0) }
                        )
                        return (resultado, seguimiento)
                    }.value
                    resultadoLimpiador = res
                    control = estado.meta
                    inicioCompresion = estado.inicioCompresion
                    inicioUsuario = estado.inicioUsuario
                }

                var csResultado: (ok: Bool, liberado: Int64, detalle: String)? = nil
                if opciones.reconstruirCoreSpotlight && comprobar() == nil {
                    self?.faseActual = 2
                    self?.progreso = 0.47
                    self?.mensaje = "Fase 2/7 · Reconstruyendo índice de CoreSpotlight"
                    self?.detalle = "Sin contraseña · no borra correos, notas ni mensajes."
                    let cs = await Task.detached(priority: .userInitiated) {
                        CoreSpotlightDiagnostico.reconstruir()
                    }.value
                    csResultado = cs
                    if cs.ok || cs.liberado > 0 {
                        coreSpotlightReconstruido = true
                    }
                }

                // Registro estructurado de Fase 2 (Limpieza de usuario + CoreSpotlight).
                if let parada = control.parada, !inicioUsuario, opciones.archivoSIGA == nil, csResultado == nil {
                    omitir("Limpieza de usuario y CoreSpotlight", "sparkles", por: parada)
                } else if tieneBorradoOComando || csResultado != nil || opciones.archivoSIGA != nil {
                    let liberadoUsuarioSinComp: Int64 = resultadoLimpiador.map { max(0, $0.liberadoMedido - $0.comprimido) } ?? 0
                    let liberadoFase2 = liberadoUsuarioSinComp + (csResultado?.liberado ?? 0) + (resultadoSIGA?.ahorro ?? 0)
                    var detallesFase2: [String] = []
                    if let resultadoSIGA {
                        detallesFase2.append("SIGA · Archivo verificado en Descargas. Ahorro neto estimado de \(Formato.bytes(resultadoSIGA.ahorro)).")
                        if let aviso = resultadoSIGA.aviso { detallesFase2.append(aviso) }
                    }
                    if let falloSIGA { detallesFase2.append(falloSIGA) }
                    if let res = resultadoLimpiador {
                        if res.elementosLimpiados > 0 {
                            detallesFase2.append("\(res.elementosLimpiados) \(res.elementosLimpiados == 1 ? "elemento procesado" : "elementos procesados")")
                        }
                        if liberadoUsuarioSinComp > 0 {
                            detallesFase2.append("\(Formato.bytes(liberadoUsuarioSinComp)) liberados al instante")
                        }
                        if res.enPapelera > 0 {
                            detallesFase2.append("\(Formato.bytes(res.enPapelera)) movidos a la Papelera (recuperables)")
                        }
                        if res.quitadoDeICloud > 0 {
                            detallesFase2.append("\(Formato.bytes(res.quitadoDeICloud)) liberados de copias locales de iCloud")
                        }
                        if !res.omitidos.isEmpty {
                            detallesFase2.append("\(res.omitidos.count) omitidos por seguridad")
                        }
                        if !res.errores.isEmpty {
                            detallesFase2.append("\(res.errores.count) avisos/errores")
                        }
                    }
                    if let cs = csResultado {
                        detallesFase2.append("CoreSpotlight: \(cs.ok ? "+\(Formato.bytes(cs.liberado))" : cs.detalle)")
                    }
                    if let parada = control.parada { detallesFase2.append(parada.detalle) }
                    let exitoF2 = (resultadoLimpiador?.errores.isEmpty ?? true) && (csResultado?.ok ?? true)
                        && !cancelacion.pedido && falloSIGA == nil && resultadoSIGA?.aviso == nil
                    registrarFase(ResultadoFaseMaximo(
                        titulo: "Limpieza de usuario y CoreSpotlight",
                        icono: "sparkles",
                        exito: exitoF2,
                        omitido: false,
                        liberado: liberadoFase2,
                        detalle: detallesFase2.isEmpty ? "Sin cambios pendientes." : detallesFase2.joined(separator: " · ")
                    ))
                } else {
                    registrarFase(ResultadoFaseMaximo(
                        titulo: "Limpieza de usuario y CoreSpotlight",
                        icono: "sparkles",
                        exito: true,
                        omitido: true,
                        liberado: 0,
                        detalle: "No había elementos de borrado ni CoreSpotlight seleccionados."
                    ))
                }

                // Registro estructurado de Fase 3 (Compresión APFS LZFSE y clones CoW).
                if let parada = control.parada, !inicioCompresion {
                    omitir("Compresión APFS (LZFSE) y clones CoW", "rectangle.compress.vertical", por: parada)
                } else if tieneCompresionOClon, let res = resultadoLimpiador {
                    let ahorroLZFSE = max(0, res.comprimido - res.unido)
                    var partesF3: [String] = []
                    if ahorroLZFSE > 0 { partesF3.append("\(Formato.bytes(ahorroLZFSE)) en LZFSE") }
                    if res.unido > 0 { partesF3.append("\(Formato.bytes(res.unido)) en clones APFS CoW") }
                    if !res.appsComprimidas.isEmpty {
                        let nombres = res.appsComprimidas.map { (Rutas.nombre($0) as NSString).deletingPathExtension }
                        partesF3.append("Apps con firma válida: \(Formato.listaCorta(nombres, maximo: 4))")
                    }
                    if res.sinPermisoApps {
                        partesF3.append("Falta permiso «Gestión de apps» para modificar alguna app")
                    }
                    if let parada = control.parada { partesF3.append(parada.detalle) }
                    if partesF3.isEmpty {
                        partesF3.append(res.detenido ? "Detenido antes de completar la compresión." : "Los archivos ya estaban optimizados o en uso.")
                    }
                    registrarFase(ResultadoFaseMaximo(
                        titulo: "Compresión APFS (LZFSE) y clones CoW",
                        icono: "rectangle.compress.vertical",
                        exito: !res.sinPermisoApps && !res.detenido && res.errores.isEmpty,
                        omitido: false,
                        liberado: res.comprimido,
                        detalle: partesF3.joined(separator: " · ")
                    ))
                } else {
                    registrarFase(ResultadoFaseMaximo(
                        titulo: "Compresión APFS (LZFSE) y clones CoW",
                        icono: "rectangle.compress.vertical",
                        exito: true,
                        omitido: true,
                        liberado: 0,
                        detalle: "No había elementos de compresión APFS ni clones CoW seleccionados."
                    ))
                }
            }

            // =========================================================================
            // FASE 4: Escudos preventivos (con Brave aún cerrada para aplicar DiskCacheSize)
            // =========================================================================
            self?.faseActual = 4
            self?.progreso = 0.52
            self?.mensaje = "Fase 4/7 · Escudos preventivos"
            self?.detalle = ""

            if let parada = comprobar() {
                omitir("Escudos preventivos", "shield.lefthalf.filled", por: parada)
            } else {
                let aplicarBrave = opciones.activarEscudoBrave && EscudosPreventivos.braveInstalado
                let aplicarGuardian = opciones.activarGuardianAutoCerrar
                if !aplicarBrave && !aplicarGuardian {
                    registrarFase(ResultadoFaseMaximo(
                        titulo: "Escudos preventivos",
                        icono: "shield.lefthalf.filled",
                        exito: true,
                        omitido: true,
                        liberado: 0,
                        detalle: "No se solicitaron cambios en los escudos preventivos."
                    ))
                } else {
                    var partesEscudos: [String] = []
                    var todoOkEscudos = true
                    if aplicarBrave {
                        self?.detalle = "Configurando límite DiskCacheSize = 256 MiB en Brave…"
                        let okBrave = await Task.detached(priority: .userInitiated) {
                            EscudosPreventivos.activarEscudoBrave(true)
                        }.value
                        if okBrave {
                            let braveCerrada = appsParaReabrir.contains { $0.nombre.lowercased().contains("brave") }
                            partesEscudos.append(braveCerrada
                                ? "Escudo Brave (256 MiB) activado con Brave cerrada: se aplicará al reabrirla."
                                : "Escudo Brave (256 MiB) activado.")
                        } else {
                            todoOkEscudos = false
                            partesEscudos.append("No se pudo escribir DiskCacheSize en las preferencias de Brave.")
                        }
                    }
                    if aplicarGuardian && comprobar() == nil {
                        self?.detalle = "Activando Guardián automático al cerrar apps…"
                        guardianObjetivo = true
                        GuardianDisco.compartido.autoAlCerrarApps = true
                        guardianRestaurado = true
                        partesEscudos.append("Guardián automático al cerrar apps activado.")
                    }
                    if let parada = control.parada { partesEscudos.append(parada.detalle) }
                    registrarFase(ResultadoFaseMaximo(
                        titulo: "Escudos preventivos",
                        icono: "shield.lefthalf.filled",
                        exito: todoOkEscudos,
                        omitido: false,
                        liberado: 0,
                        detalle: partesEscudos.joined(separator: " ")
                    ))
                }
            }

            // =========================================================================
            // FASE 5: Purga selectiva CacheDelete (uid 501, 0 contraseñas)
            // =========================================================================
            self?.faseActual = 5
            self?.progreso = 0.56
            self?.mensaje = "Fase 5/7 · Purga selectiva CacheDelete (sin contraseña)"
            self?.detalle = ""

            var accionesRootEfectivas: [DatosDelSistema.AccionSistema] = []
            for acc in opciones.accionesRoot where !accionesRootEfectivas.contains(acc) {
                accionesRootEfectivas.append(acc)
            }

            struct TrabajoCacheDelete: Sendable {
                let etiqueta: String
                let servicios: [String]
                let urgencia: Int
                let bytesObjetivo: Int64
                let esMobileAsset: Bool
                let esFSPurgeable: Bool
                let esSpotlightU4: Bool
            }

            var trabajosCD: [TrabajoCacheDelete] = []
            if opciones.purgarMobileAssetU4 && opciones.bytesMobileAssetU4 > 0 {
                trabajosCD.append(TrabajoCacheDelete(
                    etiqueta: "MobileAsset (Urgency 4)",
                    servicios: ["com.apple.mobileassetd.cache-delete"],
                    urgencia: 4,
                    bytesObjetivo: max(opciones.bytesMobileAssetU4, 4_000_000_000),
                    esMobileAsset: true,
                    esFSPurgeable: false,
                    esSpotlightU4: false
                ))
            }
            if opciones.purgarFSPurgeableU3 && opciones.bytesFSPurgeableU3 > 0 {
                trabajosCD.append(TrabajoCacheDelete(
                    etiqueta: "fspurgeable y contenedores (Urgency 3)",
                    servicios: ["com.apple.fspurgeable_data", "com.apple.cache_delete_app_container_caches"],
                    urgencia: 3,
                    bytesObjetivo: max(opciones.bytesFSPurgeableU3, 2_500_000_000),
                    esMobileAsset: false,
                    esFSPurgeable: true,
                    esSpotlightU4: false
                ))
            }
            switch opciones.modoSpotlight {
            case .noTocar:
                break
            case .conservadorU3:
                trabajosCD.append(TrabajoCacheDelete(
                    etiqueta: "Spotlight conservador (Urgency 3)",
                    servicios: ["com.apple.metadata.mds.cachedelete"],
                    urgencia: 3,
                    bytesObjetivo: max(opciones.bytesSpotlightU3, 2_000_000_000),
                    esMobileAsset: false,
                    esFSPurgeable: false,
                    esSpotlightU4: false
                ))
            case .completoU4:
                trabajosCD.append(TrabajoCacheDelete(
                    etiqueta: "Spotlight completo (Urgency 4)",
                    servicios: ["com.apple.metadata.mds.cachedelete"],
                    urgencia: 4,
                    bytesObjetivo: max(opciones.bytesSpotlightU4, 5_000_000_000),
                    esMobileAsset: false,
                    esFSPurgeable: false,
                    esSpotlightU4: true
                ))
            }

            if let parada = comprobar() {
                omitir("Purga selectiva CacheDelete (0 contraseñas)", "internaldrive.fill", por: parada)
            } else if trabajosCD.isEmpty {
                registrarFase(ResultadoFaseMaximo(
                    titulo: "Purga selectiva CacheDelete (0 contraseñas)",
                    icono: "internaldrive.fill",
                    exito: true,
                    omitido: true,
                    liberado: 0,
                    detalle: "No se seleccionaron servicios purgables de CacheDelete."
                ))
            } else {
                var liberadoCD: Int64 = 0
                var detallesCD: [String] = []
                var exitoCD = true

                for (idx, job) in trabajosCD.enumerated() {
                    if let parada = comprobar() {
                        detallesCD.append(parada.detalle)
                        break
                    }
                    self?.detalle = "Purgando \(job.etiqueta)…"
                    self?.progreso = 0.56 + 0.20 * (Double(idx) / Double(max(trabajosCD.count, 1)))

                    let resCD = await Task.detached(priority: .userInitiated) {
                        DatosDelSistema.purgarCacheDelete(
                            servicios: job.servicios,
                            urgencia: job.urgencia,
                            bytesObjetivo: job.bytesObjetivo,
                            timeout: 120,
                            cancelado: { cancelacion.pedido }
                        )
                    }.value

                    liberadoCD += resCD.liberadoMedido
                    if job.esMobileAsset && (resCD.ok || resCD.liberadoMedido > 0) {
                        mobileAssetPurgado = true
                    }
                    if job.esFSPurgeable && (resCD.ok || resCD.liberadoMedido > 0) {
                        fspurgeablePurgado = true
                    }
                    if job.esSpotlightU4 {
                        if resCD.bloqueadoPorEntitlement {
                            exitoCD = false
                            detallesCD.append("macOS no autorizó la purga de Spotlight. Se mantuvo el plan confirmado.")
                        } else {
                            if resCD.ok || resCD.liberadoMedido > 0 {
                                spotlightCompletoEjecutado = true
                            }
                            detallesCD.append("\(job.etiqueta): \(resCD.liberadoMedido > 0 ? "+\(Formato.bytes(resCD.liberadoMedido))" : resCD.detalle)")
                            if !resCD.ok { exitoCD = false }
                        }
                    } else {
                        if !resCD.ok { exitoCD = false }
                        detallesCD.append("\(job.etiqueta): \(resCD.liberadoMedido > 0 ? "+\(Formato.bytes(resCD.liberadoMedido))" : resCD.detalle)")
                    }
                }

                registrarFase(ResultadoFaseMaximo(
                    titulo: "Purga selectiva CacheDelete (0 contraseñas)",
                    icono: "internaldrive.fill",
                    exito: exitoCD && !cancelacion.pedido,
                    omitido: false,
                    liberado: liberadoCD,
                    detalle: detallesCD.joined(separator: " · ")
                ))
            }

            // =========================================================================
            // FASE 6: Una única llamada --maximo-root (máx. 1 contraseña)
            // =========================================================================
            self?.faseActual = 6
            self?.progreso = 0.78
            self?.mensaje = "Fase 6/7 · Mantenimiento de administrador (máx. 1 contraseña)"
            self?.detalle = ""

            let desactivarSleepEfectivo = opciones.desactivarSleepimage
            let accionesRootFinal = accionesRootEfectivas.filter { $0 != .desactivarSleepimage }
            let requiereRoot = !accionesRootFinal.isEmpty
                || opciones.limpiarServiciosHuerfanos
                || opciones.optimizarAppsRoot
                || opciones.optimizarCLT
                || desactivarSleepEfectivo

            if let parada = comprobar() {
                omitir("Mantenimiento de administrador (1 contraseña)", "key.fill", por: parada)
            } else if !requiereRoot {
                registrarFase(ResultadoFaseMaximo(
                    titulo: "Mantenimiento de administrador (1 contraseña)",
                    icono: "key.fill",
                    exito: true,
                    omitido: true,
                    liberado: 0,
                    detalle: "No se requirió contraseña de administrador."
                ))
            } else {
                var partesPrompt: [String] = accionesRootFinal.map(\.titulo)
                if opciones.limpiarServiciosHuerfanos { partesPrompt.append("servicios huérfanos en /Library") }
                if opciones.optimizarAppsRoot { partesPrompt.append("optimización APFS sin pérdida de apps de root") }
                if opciones.optimizarCLT { partesPrompt.append("compresión APFS de Command Line Tools") }
                if desactivarSleepEfectivo { partesPrompt.append("desactivar hibernación a disco (sleepimage)") }
                let resumenAcciones = Formato.lista(partesPrompt)
                let resumenPrompt = "LimpiadorMac necesita tu contraseña de administrador (1 sola vez) para: \(resumenAcciones)."
                self?.detalle = "Solicitando 1 sola autorización para: \(resumenAcciones)…"

                let rRoot = await Task.detached(priority: .userInitiated) {
                    OptimizadorAppsRoot.lanzarMaximoRootConContrasena(
                        acciones: accionesRootFinal,
                        serviciosHuerfanos: opciones.limpiarServiciosHuerfanos,
                        optimizarAppsRoot: opciones.optimizarAppsRoot,
                        optimizarCLT: opciones.optimizarCLT,
                        desactivarSleepimage: desactivarSleepEfectivo,
                        resumenPrompt: resumenPrompt,
                        appsAprobadas: opciones.appsAprobadas,
                        serviciosAprobados: opciones.serviciosAprobados
                    )
                }.value

                if rRoot.cancelado {
                    registrarFase(ResultadoFaseMaximo(
                        titulo: "Mantenimiento de administrador (1 contraseña)",
                        icono: "key.fill",
                        exito: false,
                        omitido: true,
                        liberado: 0,
                        detalle: "Cancelaste la contraseña de administrador: no se ejecutaron acciones de sistema."
                    ))
                } else {
                    if rRoot.sleepimageDesactivado {
                        sleepimageDesactivadoEnEjecucion = true
                    }
                    if accionesRootFinal.contains(.reconstruirSpotlight) && (rRoot.ok || rRoot.liberadoMedido > 0) {
                        spotlightCompletoEjecutado = true
                    }
                    var partesRoot = rRoot.detalles
                    if !rRoot.errores.isEmpty {
                        partesRoot.append("Avisos: \(rRoot.errores.joined(separator: "; "))")
                    }
                    let detalleRoot = partesRoot.isEmpty
                        ? (rRoot.ok
                           ? "Mantenimiento de administrador completado (\(Formato.bytes(rRoot.liberadoMedido)) liberados)."
                           : "No se pudieron completar todas las operaciones de administrador.")
                        : partesRoot.joined(separator: " · ")

                    registrarFase(ResultadoFaseMaximo(
                        titulo: "Mantenimiento de administrador (1 contraseña)",
                        icono: "key.fill",
                        exito: rRoot.ok,
                        omitido: false,
                        liberado: rRoot.liberadoMedido,
                        detalle: detalleRoot
                    ))
                }
            }

            // =========================================================================
            // FASE 7: Reapertura garantizada de apps + medición real final estabilizada
            // =========================================================================
            self?.faseActual = 7
            self?.progreso = 0.92
            self?.mensaje = "Fase 7/7 · Reabriendo apps y midiendo espacio real"

            if pausarGuardian && !guardianRestaurado {
                GuardianDisco.compartido.autoAlCerrarApps = guardianObjetivo
                guardianRestaurado = true
            }

            let libreAntesDeReabrir = inicio.inicial?.comparable(LecturaDiscoMaximo.actual())
            let huboActividad = fases.contains { !$0.omitido }
            var appsReabiertas: [String] = []
            if !appsParaReabrir.isEmpty {
                self?.detalle = "Reabriendo \(Formato.lista(appsParaReabrir.map(\.nombre)))…"
                appsReabiertas = await Self.reabrirApps(appsParaReabrir)
                appsReabiertasYa = true
            }

            self?.progreso = 0.96
            self?.detalle = "Estabilizando lectura real de APFS…"
            let (huella, final) = await Task.detached(priority: .userInitiated) {
                (huboActividad ? HuellaMaximo.medir() : nil, inicio.inicial?.estabilizar())
            }.value
            let medicionValida = control.parada != .volumen && libreAntesDeReabrir != nil && final != nil
            let libreDespues = final ?? 0
            let liberadoReal = medicionValida ? libreDespues - libreAntes : 0

            if let plan = opciones.archivoSIGA, resultadoSIGA != nil || falloSIGA != nil {
                almacen.finalizarArchivoSIGA(plan, resultado: resultadoSIGA)
            }
            if huboActividad {
                almacen.aplicarResultadoOrquestador(resultadoLimpiador, refrescarSistema: true)
            } else {
                almacen.refrescarTrasAccionExterna()
            }

            var notasRebote: [String] = []
            if spotlightCompletoEjecutado {
                notasRebote.append("Spotlight reconstruirá su índice (.Spotlight-V100) en segundo plano durante 1–4 horas; parte del espacio volverá a ocuparse al terminar y las búsquedas pueden salir incompletas mientras tanto.")
            }
            if coreSpotlightReconstruido {
                notasRebote.append("CoreSpotlight regenerará su índice limpio en segundo plano sin afectar correos, notas ni mensajes.")
            }
            if fspurgeablePurgado {
                notasRebote.append("Los modelos y cachés purgables del sistema (fspurgeable / contenedores de apps) pueden rebotar parcialmente conforme vuelvas a usar tus apps y funciones de macOS.")
            }
            if mobileAssetPurgado {
                notasRebote.append("Los recursos bajo demanda de MobileAsset (Urgency 4) solo se volverán a descargar si activas de nuevo la función que los utiliza.")
            }
            if sleepimageDesactivadoEnEjecucion {
                notasRebote.append("Hibernación a disco (sleepimage) desactivada. Es 100 % reversible desde Datos del sistema o en Terminal con: sudo pmset -a hibernatemode 3 standby 1")
            }
            if let resL = resultadoLimpiador, !resL.volveraACrecer.isEmpty {
                notasRebote.append("Volverá a crecer con el uso habitual: \(Formato.lista(resL.volveraACrecer)).")
            }
            if let resL = resultadoLimpiador, resL.enPapelera > 0 {
                notasRebote.append("Se movieron \(Formato.bytes(resL.enPapelera)) a la Papelera (elementos Revisar o apps): puedes deshacerlo o vaciar la Papelera para liberar ese espacio en disco.")
            }

            var partesFase7: [String] = []
            if !appsReabiertas.isEmpty {
                partesFase7.append("Apps reabiertas: \(Formato.lista(appsReabiertas)).")
                if medicionValida, let libreAntesDeReabrir {
                    partesFase7.append("Libre antes de reabrir \(Formato.bytes(libreAntesDeReabrir)), después \(Formato.bytes(libreDespues)).")
                    if libreAntesDeReabrir > libreDespues {
                        notasRebote.append("Durante la reapertura se ocuparon \(Formato.bytes(libreAntesDeReabrir - libreDespues)) netos en todo el volumen. También influyen otros procesos.")
                    }
                }
            }
            let reabiertasTodas = appsReabiertas.count == Set(appsParaReabrir.map { $0.url.path }).count
            if !reabiertasTodas {
                partesFase7.append("No pude volver a abrir todas las apps cerradas.")
            }
            let signo = liberadoReal < 0 ? "−" : "+"
            if medicionValida {
                partesFase7.append("Espacio libre real: \(Formato.bytes(libreAntes)) → \(Formato.bytes(libreDespues)) (\(signo)\(Formato.bytes(abs(liberadoReal)))).")
                if control.parada == .objetivo && libreDespues < opciones.objetivo {
                    notasRebote.append("Al llegar a la meta se omitieron los pasos pendientes. Tras la medición final faltan \(Formato.bytes(opciones.objetivo - libreDespues)). No se repitió la limpieza.")
                }
            } else {
                partesFase7.append("No pude verificar el espacio en el mismo volumen. El ahorro real es desconocido.")
            }

            registrarFase(ResultadoFaseMaximo(
                titulo: "Reapertura de apps y medición final",
                icono: "checkmark.circle.fill",
                exito: medicionValida && reabiertasTodas,
                omitido: false,
                liberado: liberadoReal,
                detalle: partesFase7.joined(separator: " ")
            ))

            let fueDetenido = control.parada == .cancelacion || (control.parada == nil && cancelacion.pedido)
            if !fueDetenido, huboActividad, medicionValida, libreDespues > 0 {
                UserDefaults.standard.set(libreDespues, forKey: LoteMaximo.claveUltimoLibre)
                huella?.guardar()
            }
            if huboActividad {
                let lectura = medicionValida
                    ? "libre \(Formato.bytes(libreAntes)) → \(Formato.bytes(libreDespues))"
                    : "cambio sin verificar"
                Historial.registrar([
                    "orquestador máximo\t\(liberadoReal)\t\(lectura) (\(fases.count) fases, detenido=\(fueDetenido), parada por meta=\(control.parada == .objetivo))"
                ])
            }

            self?.progreso = 1.0
            if fueDetenido {
                self?.mensaje = "Ejecución detenida de forma segura"
            } else if !medicionValida {
                self?.mensaje = "No se pudo verificar el espacio del volumen"
            } else if control.parada == .objetivo {
                self?.mensaje = libreDespues >= opciones.objetivo ? "Meta de espacio libre alcanzada" : "La meta se alcanzó temporalmente"
            } else {
                self?.mensaje = "«Liberar al máximo» completado"
            }
            self?.detalle = medicionValida ? "Cambio del espacio libre en disco · \(signo)\(Formato.bytes(abs(liberadoReal)))." : "Cambio de espacio sin verificar."
            self?.resumen = ResumenEjecucionMaximo(
                libreAntes: libreAntes,
                libreDespues: libreDespues,
                liberadoReal: liberadoReal,
                fases: fases,
                appsReabiertas: appsReabiertas,
                appsNoCerradas: appsNoCerradas,
                notasRebote: notasRebote,
                detenido: fueDetenido,
                archivoSIGA: resultadoSIGA,
                objetivo: opciones.objetivo,
                paradaPorObjetivo: control.parada == .objetivo,
                medicionValida: medicionValida
            )
            self?.enMarcha = false
            self?.deteniendo = false
        }
    }

    // MARK: - Reapertura segura de apps cerradas en Fase 1

    /// Reabre en segundo plano (sin robar el foco a LimpiadorMac) cada app cerrada en la Fase 1 y devuelve los nombres
    /// que se lanzaron correctamente.
    private static func reabrirApps(_ apps: [(nombre: String, url: URL)]) async -> [String] {
        var reabiertas: [String] = []
        var vistas = Set<String>()
        for app in apps where vistas.insert(app.url.path).inserted {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                NSWorkspace.shared.openApplication(at: app.url, configuration: config) { _, error in
                    cont.resume(returning: error == nil)
                }
            }
            if ok {
                reabiertas.append(app.nombre)
            }
        }
        return reabiertas
    }

    /// Respaldo no-async para `defer` si la tarea se cancelara abruptamente antes de alcanzar la Fase 7.
    private static func reabrirAppsSinEsperar(_ apps: [(nombre: String, url: URL)]) {
        var vistas = Set<String>()
        for app in apps where vistas.insert(app.url.path).inserted {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: app.url, configuration: config) { _, _ in }
        }
    }
}
