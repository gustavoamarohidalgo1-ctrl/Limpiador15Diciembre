import AppKit
import SwiftUI

struct HojaConfirmacion: View {
    @EnvironmentObject var almacen: Almacen
    @Environment(\.dismiss) private var cerrar
    @EstadoVista private var modo: ModoLimpieza = .papelera
    /// El último modo que elegiste tú en esta hoja (vacío si nunca cambiaste el que te propuso): la hoja abre en él, salvo
    /// «Eliminar definitivamente» con algo marcado que no se regenera (`seRegenera`), que abre en la Papelera.
    @AppStorage("modoLimpieza") private var ultimoModo = ""
    /// El modo con el que abrió la hoja: si limpias con él, no se guarda (no lo elegiste tú).
    @EstadoVista private var propuesto: ModoLimpieza?
    @EstadoVista private var entendido = false

    /// Se regenera de verdad, como lo que marca solo «Liberar al máximo»: Seguro y marcable, de un nivel que se marca solo
    /// (normal o máximo), sin ningún aviso y sin borrar lo que entrega un proyecto (`.borraSalidas`). Solo entonces se
    /// propone «Eliminar definitivamente» y se dice que «se regenera».
    static func seRegenera(_ el: Elemento) -> Bool {
        el.riesgo == .seguro && el.marcable && el.nivel <= .maximo && el.avisos.isEmpty && !PlanMaximo.borraSalidas([el])
    }

    /// El modo con el que abre la hoja: el que elegiste la última vez (`guardado`) o, si nunca elegiste uno, «Eliminar
    /// definitivamente» solo si todo lo marcado se regenera (`seRegenera`). Si algo no se regenera (salidas de un proyecto,
    /// algo con avisos o que no se marca solo y marcaste tú), abre en la Papelera aunque eligieras eliminar: así se puede
    /// deshacer.
    static func modoInicial(guardado: String, efectivos: [Elemento]) -> ModoLimpieza {
        let todoRegenerable = !efectivos.isEmpty && efectivos.allSatisfy(seRegenera)
        guard let elegido = ModoLimpieza(rawValue: guardado) else { return todoRegenerable ? .definitivo : .papelera }
        return elegido == .definitivo && !todoRegenerable ? .papelera : elegido
    }

    var body: some View {
        let sel = almacen.efectivos
        let todoRegenerable = !sel.isEmpty && sel.allSatisfy(Self.seRegenera)
        let seguros = sel.filter { $0.riesgo == .seguro }
        let revisar = sel.filter { $0.riesgo == .revisar }
        let cuidado = sel.filter { $0.riesgo == .cuidado }
        let abiertos = sel.filter { $0.abiertoAhora }
        let servicios = Array(Set(abiertos.filter(\.usadoPorServicio).compactMap(\.usadoPor))).sorted()
        let deApps = abiertos.filter { !$0.usadoPorServicio }
        // Lo recomendado que no está marcado porque algo lo usa (o cambió hace poco), y lo que ya se liberó desde entonces:
        // «Comprobar otra vez» lo vuelve a mirar y lo marca.
        let sinMarcar = almacen.visibles.filter { !$0.seleccionado && !$0.desmarcadoAMano }
        let esperan = sinMarcar.filter(\.recomendadoEnEspera)
        let libres = sinMarcar.filter { $0.recomendable && !$0.recomendado }
        let irreversibles = sel.filter { $0.accion.esIrreversible }
        let comprimir = sel.filter { $0.accion.noBorraNada && !$0.accion.une && !$0.accion.quitaDescarga && !$0.accion.comprimeApps }
        let apps = sel.filter { $0.accion.comprimeApps }
        let nube = sel.filter { $0.accion.quitaDescarga }
        let unir = sel.filter { $0.accion.une }
        let comandos = sel.compactMap { $0.accion.lineaDeComando }

        VStack(alignment: .leading, spacing: 16) {
            if almacen.limpiando {
                ProgresoLimpieza()
            } else {
                HStack(spacing: 14) {
                    Image(systemName: "sparkles").font(.system(size: 34)).foregroundStyle(.tint)
                    VStack(alignment: .leading) {
                        Text("Limpiar \(Formato.bytes(almacen.bytesSeleccionados))").font(.title.weight(.bold))
                        Text("\(sel.count) elementos seleccionados").foregroundStyle(.secondary)
                    }
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        GrupoRiesgo(riesgo: .seguro, elementos: seguros, resumido: true)
                        GrupoRiesgo(riesgo: .revisar, elementos: revisar, resumido: false)
                        GrupoRiesgo(riesgo: .cuidado, elementos: cuidado, resumido: false)
                    }
                }
                .frame(maxHeight: 300)

                if !abiertos.isEmpty || !esperan.isEmpty || !libres.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "bolt.circle.fill").foregroundStyle(.orange).font(.title3)
                        VStack(alignment: .leading, spacing: 4) {
                            if !abiertos.isEmpty {
                                Text("Hay \(abiertos.count) \(abiertos.count == 1 ? "elemento" : "elementos") en uso ahora mismo")
                                    .font(.callout.weight(.semibold))
                            }
                            if !deApps.isEmpty {
                                Text("Cierra \(Formato.listaCorta(Array(Set(deApps.compactMap { $0.usadoPor ?? $0.dueno })).sorted())) antes de limpiar. Si siguen abiertas, me saltaré sus archivos para no causarles problemas.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if !servicios.isEmpty {
                                Text(servicios.count == 1
                                     ? "Lo de \(servicios[0]) lo usa un servicio de macOS sin ventana que siempre está en marcha: no hace falta cerrarlo. Me lo salto mientras lo use."
                                     : "Lo de \(Formato.listaCorta(servicios)) lo usan servicios de macOS sin ventana que siempre están en marcha: no hace falta cerrarlos. Me lo salto mientras lo usen.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if !esperan.isEmpty {
                                let quienes = Array(Set(esperan.compactMap { $0.usadoPor ?? $0.dueno })).sorted()
                                Text("De lo recomendado, \(Formato.bytes(Totales.sumaSinRepetir(esperan))) no está marcado porque \(quienes.isEmpty ? "algo" : Formato.listaCorta(quienes)) lo está usando o cambió hace poco. Si lo cierras, pulsa «Comprobar otra vez» y lo añado.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if !libres.isEmpty {
                                Text("\(Formato.bytes(Totales.sumaSinRepetir(libres))) de lo recomendado que estaba en uso ya está libre: pulsa «Comprobar otra vez» para añadirlo.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Comprobar otra vez") { almacen.comprobarAppsAbiertas(volverAMarcar: true) }
                            .controlSize(.small)
                            .disabled(almacen.comprobando)
                            .help("Vuelve a mirar qué está en uso y marca lo recomendado que ya esté libre (salvo lo que desmarcaste tú)")
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }

                // Apps abiertas que no dejan limpiar cachés seguras (que no están marcadas por eso): se cierran una a una,
                // solo si pulsas su botón.
                AppsQueBloquean(niveles: [.normal], modo: modo, maximo: false)

                if !comprimir.isEmpty {
                    Label("\(Formato.listaCorta(comprimir.map(\.nombre))) no \(comprimir.count == 1 ? "borra" : "borran") nada: \(comprimir.count == 1 ? "guarda" : "guardan") comprimidos archivos que llevan días sin cambios y se leen igual. Va al final, tarda un poco y lo puedes detener.",
                          systemImage: "rectangle.compress.vertical")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !apps.isEmpty {
                    Label(apps.count == 1
                          ? "Comprimir \(apps[0].dueno ?? apps[0].nombre) no cambia ningún archivo: se abre igual y compruebo su firma antes y después. Solo con la app cerrada; macOS puede pedir el permiso «Gestión de apps». Si después no se abre bien, la descomprimes en Análisis › Descomprimir una app."
                          : "Comprimir \(Formato.listaCorta(apps.compactMap(\.dueno))) no cambia ningún archivo: se abren igual y compruebo su firma antes y después. Solo con las apps cerradas; macOS puede pedir el permiso «Gestión de apps». Si una no se abre bien, la descomprimes en Análisis › Descomprimir una app.",
                          systemImage: "app.badge.checkmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !unir.isEmpty {
                    Label("Unir \(unir.count == 1 ? "un grupo" : "\(unir.count) grupos") de copias idénticas no borra nada: cada copia sigue en su sitio y el disco guarda su contenido una sola vez. Antes de cambiar cada una la comparo byte a byte.",
                          systemImage: "square.on.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !nube.isEmpty {
                    Label("Quitar las copias locales de iCloud no borra nada: los archivos siguen en iCloud y en su carpeta, y se descargan al abrirlos (necesita internet). Antes de quitar cada una compruebo que esté subida y sin cambios.",
                          systemImage: "icloud.and.arrow.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !comandos.isEmpty {
                    Label("Ejecuto \(comandos.count == 1 ? "el comando oficial" : "los comandos oficiales") \(Formato.lista(comandos.map { "«\($0)»" })): lo que quitan lo decide la propia herramienta, y lo que digan queda en el historial.",
                          systemImage: "terminal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !irreversibles.isEmpty {
                    Label("\(Formato.listaCorta(irreversibles.map(\.nombre))) no \(irreversibles.count == 1 ? "pasa" : "pasan") por la Papelera: se \(irreversibles.count == 1 ? "borra" : "borran") al instante y no se puede deshacer.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Picker("", selection: $modo) {
                        ForEach(ModoLimpieza.allCases) { Text($0.titulo).tag($0) }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    Text(modo.descripcion).font(.caption).foregroundStyle(.secondary)
                    Text(cuantoLibera).font(.caption.weight(.medium))
                    if modo == .papelera && todoRegenerable {
                        Label("Todo lo marcado es Seguro (se regenera): con «Eliminar definitivamente» se libera ya, sin esperar a vaciar la Papelera.",
                              systemImage: "lightbulb")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                if !cuidado.isEmpty {
                    Toggle(isOn: $entendido) {
                        Text("Revisé lo marcado como «Cuidado» y quiero borrarlo")
                            .font(.callout.weight(.medium))
                    }
                    .toggleStyle(.checkbox)
                }

                HStack {
                    Spacer()
                    Button("Cancelar") { cerrar() }
                        .keyboardShortcut(.cancelAction)
                    Button(role: modo == .definitivo ? .destructive : nil) {
                        // Solo se recuerda lo que elegiste tú: aceptar el modo propuesto no lo fija para las demás veces.
                        if modo != propuesto { ultimoModo = modo.rawValue }
                        almacen.limpiar(modo: modo)
                    } label: {
                        Text(modo == .papelera ? "Mover a la Papelera" : "Eliminar definitivamente")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(modo == .definitivo ? .red : .accentColor)
                    // Mientras se vuelve a mirar qué está en uso, la selección todavía puede cambiar.
                    .disabled(sel.isEmpty || (!cuidado.isEmpty && !entendido) || almacen.comprobando)
                    .help(almacen.comprobando ? "Espera un momento: estoy mirando qué está en uso"
                          : "Hay que hacer clic: por seguridad, la tecla Enter no borra nada")
                }
            }
        }
        .padding(24)
        .frame(width: 580)
        .interactiveDismissDisabled(almacen.limpiando)
        .onAppear {
            // El modo que elegiste la última vez. Si nunca elegiste uno: «Mover a la Papelera», salvo que todo lo marcado se
            // regenere de verdad, que se puede eliminar y liberar ya (`modoInicial`).
            modo = Self.modoInicial(guardado: ultimoModo, efectivos: almacen.efectivos)
            propuesto = modo
        }
        .task {
            almacen.comprobarAppsAbiertas()
        }
    }

    /// Lo que libera de verdad cada modo (sin lo que comparten con clones que se quedan).
    private var cuantoLibera: String {
        let total = almacen.bytesSeleccionados
        let alInstante = almacen.bytesAlInstante
        // Lo que no pasa por la Papelera (simuladores, git, comprimir…) se libera igual en los dos modos. Se calcula como
        // la diferencia para no contar lo que se comprime y a la vez se borra.
        let sinPapelera = max(0, total - Totales.sumaSinRepetir(almacen.efectivos.filter { $0.accion == .borrar }))
        switch modo {
        case .papelera:
            return sinPapelera > 0
                ? "Ahora se liberan unos \(Formato.bytes(sinPapelera)) (lo que no pasa por la Papelera); el resto, unos \(Formato.bytes(max(0, total - sinPapelera))), al vaciar la Papelera."
                : "Ahora no se libera nada: unos \(Formato.bytes(total)) se liberan al vaciar la Papelera."
        case .definitivo:
            return total > alInstante
                ? "Se liberan unos \(Formato.bytes(alInstante)) al instante; los \(Formato.bytes(total - alInstante)) de Revisar, Cuidado y las apps, al vaciar la Papelera."
                : "Se liberan unos \(Formato.bytes(total)) al instante."
        }
    }

}

/// «Liberar al máximo»: un único lote local con un botón maestro
/// respaldado por `OrquestadorMaximo` (7 fases deterministas, cierre suave ⌘Q e intento de reapertura, CacheDelete
/// sin contraseña y como máximo 1 contraseña de administrador). Lo que puede ser valioso (`Cuidado`) nunca se marca solo.
struct HojaMaximo: View {
    @EnvironmentObject var almacen: Almacen
    @ObservedObject private var sistema = EstadoSistema.compartido
    @ObservedObject private var orquestador = OrquestadorMaximo.compartido
    @Environment(\.dismiss) private var cerrar
    /// Lo más alto que puede ser la lista de bloques antes de desplazarse.
    var altoLista: CGFloat = 500

    @ObservedObject private var guardian = GuardianDisco.compartido
    @EstadoVista private var conSinBorrar = true
    @EstadoVista private var conCoste = true
    @EstadoVista private var conAMano = true
    @EstadoVista private var conservarBun = false
    @EstadoVista private var conservarInstalaciones = false
    @EstadoVista private var dependenciasConfirmadas = Set<UUID>()
    @EstadoVista private var archivarSIGA = false
    @EstadoVista private var resultadosPruebas = Set<UUID>()
    @EstadoVista private var incluirOptIn = false
    @EstadoVista private var incluirAgresivos = false
    @EstadoVista private var cerrarAppsAuto = true
    @EstadoVista private var appsSaltadas = Set<String>()
    @EstadoVista private var proyectosSaltados = Set<String>()
    @EstadoVista private var cierresConfirmados = CierresDeSesion()
    @EstadoVista private var detenerGradleAuto = true
    @EstadoVista private var activarEscudoBraveAuto = false
    @EstadoVista private var purgarMobileAssetU4 = false
    @EstadoVista private var purgarFSPurgeableU3 = true
    @EstadoVista private var modoSpotlight: ModoSpotlightMaximo = .conservadorU3
    @EstadoVista private var reconstruirCoreSpotlightAuto = false
    @EstadoVista private var incluirRootSistema = true
    @EstadoVista private var incluirOptRoot = true
    @EstadoVista private var incluirSleepimage = false
    @EstadoVista private var adicional: MedicionAdicional?
    @EstadoVista private var midiendoAdicional = false
    @EstadoVista private var intentoMedicion = false
    @EstadoVista private var avisoAdicional: String?
    @EstadoVista private var confirmacionSistema = [String]()
    @EstadoVista private var entendido = false
    @EstadoVista private var entendidoAgresivo = false
    @EstadoVista private var braveInstalado = false
    @EstadoVista private var crecimientos: [String] = []
    @EstadoVista private var cambioSpotlightManual = false

    private struct CalculoMaximo {
        let archivoSIGA: ArchivoSIGA.Plan?
        let nivelesActivos: Set<NivelMarcado>
        let plan: PlanMaximo
        let listaUsuario: [Elemento]
        let appsActivas: [BloqueoDeApp]
        let lote: LoteMaximo
        let bytesMobileAsset: Int64
        let bytesFSPurgeable: Int64
        let bytesSpotlightCD: Int64
        let bytesCoreSpotlight: Int64
        let local: LimpiezaLocal
        let bytesSleepDisponible: Int64
        let advertenciasSistema: [String]
        let dependencias: Set<UUID>
        let requiereContrasena: Bool
        let conCuidado: Bool
        let necesitaConfirmarAgresivo: Bool
        let tieneAlgoQueHacer: Bool
    }

    /// Recursos de Xcode protegidos por SIP (Modelo predictivo y Documentación): incluye tanto `liberable` (con Xcode)
    /// como `quiza` (huérfanos sin Xcode: docs purgable vía U4 y CodeLM bloqueado por SIP/UAF).
    private var recursosXcode: [DatosDelSistema.Recurso] {
        (sistema.informe?.componentesCondicionales ?? []).filter {
            ($0.id == .prediccionXcode || $0.id == .documentacionXcode) && ($0.liberable + $0.quiza) > 0
        }
    }

    /// Modelos de dictado sin conexión y voces de Siri/Accesibilidad que no se usan (sin desactivar Apple Intelligence).
    private var recursosDictadoYVoces: [DatosDelSistema.Recurso] {
        (sistema.informe?.componentesCondicionales ?? []).filter {
            ($0.id == .dictado || $0.id == .voces) && ($0.liberable + $0.quiza) > 0
        }
    }

    private func calcular() -> CalculoMaximo {
        let nivelesActivos: Set<NivelMarcado> = conCoste ? [.normal, .maximo] : [.normal]
        var plan = PlanMaximo.calcular(almacen.visibles, bloqueos: almacen.bloqueos)
        let propuesta = CierresDeSesion(
            activas: almacen.cierresDeSesion.activas.filter { almacen.cierres[$0.bloqueo.id] == nil },
            proyectos: almacen.cierresDeSesion.proyectos)
        // Cada selección se refiere al inventario de esta hoja, nunca a carpetas descubiertas después.
        let archivoSIGA = archivarSIGA ? almacen.propuestaSIGA : nil
        let lote = LoteMaximo(plan: plan, visibles: almacen.visibles, indice: almacen.indice,
            bloqueos: almacen.bloqueos.filter { almacen.cierres[$0.bundleID] == nil },
            bloqueoGradle: almacen.bloqueoGradle, saltadas: appsSaltadas,
            propuesta: propuesta, proyectosSaltados: proyectosSaltados,
            cerrarApps: cerrarAppsAuto, detenerGradle: detenerGradleAuto,
            comprimir: conSinBorrar, coste: conCoste, manual: conAMano,
            incluirOptIn: incluirOptIn, agresivos: incluirAgresivos,
            conservarBun: conservarBun, resultados: resultadosPruebas,
            conservarInstalaciones: conservarInstalaciones, archivar: archivoSIGA?.raices ?? [],
            deficit: max(0, guardian.metaBytes - almacen.disco.libre))
        if !lote.excluidos.isEmpty {
            plan.regenera.removeAll { lote.excluidos.contains($0.id) }
            plan.sinBorrar.removeAll { lote.excluidos.contains($0.id) }
            plan.cuesta.removeAll { lote.excluidos.contains($0.id) }
            plan.aMano.removeAll { lote.excluidos.contains($0.id) }
            plan.optInHuerfanos.removeAll { lote.excluidos.contains($0.id) }
            plan.agresivos.removeAll { lote.excluidos.contains($0.id) }
        }
        let previstos = Set(lote.inmediatos.map(\.id))
        plan.fuera.removeAll { previstos.contains($0.id) }
        let listaUsuario = lote.usuario
        let appsActivas = lote.apps
        let inf = sistema.informe
        let pd = inf?.purgableDetalle
        let tieneXcode = inf?.tieneXcodeInstalado ?? true

        let bytesMobileAsset: Int64 = (purgarMobileAssetU4 && !tieneXcode) ? (pd?.mobileAssetUrgencia4 ?? 0) : 0
        let bytesFSPurgeable: Int64 = purgarFSPurgeableU3 ? ((pd?.fspurgeable ?? 0) + (pd?.appContainers ?? 0)) : 0
        let bytesSpotlightCD: Int64 = {
            guard let pd else { return 0 }
            switch modoSpotlight {
            case .noTocar: return 0
            case .conservadorU3: return pd.spotlightUrgencia3
            case .completoU4: return pd.spotlightUrgencia4
            }
        }()

        let bytesCoreSpotlight: Int64 = (reconstruirCoreSpotlightAuto && inf?.coreSpotlight?.inflado == true)
            ? (inf?.coreSpotlight?.ahorroEstimado ?? 0)
            : 0

        let local = LimpiezaLocal(disco: almacen.disco, lote: lote, visibles: almacen.visibles,
            informe: inf, limpiarSistema: incluirRootSistema, optimizar: incluirOptRoot,
            comprimir: conSinBorrar, saltadas: appsSaltadas, adicional: adicional)
        let bytesSleepDisponible = inf?.sleepimage ?? 0
        let eliminaSistema = incluirRootSistema && (!local.acciones.isEmpty || !local.servicios.isEmpty)
        let requiereContrasena = eliminaSistema || (incluirOptRoot && local.optimizacion != nil)
            || (incluirSleepimage && bytesSleepDisponible > 0)
        let advertencias = eliminaSistema
            ? local.acciones.map(\.titulo) + local.servicios.map(\.id) : []
        let dependencias = Set(lote.inmediatos.filter(\.retiraDependenciasNode).map(\.id))

        let conCuidado = conAMano && plan.aMano.contains { $0.riesgo == .cuidado }
        let necesitaConfirmarAgresivo = incluirAgresivos && !plan.agresivos.isEmpty
        let tieneAlgoQueHacer = archivoSIGA != nil || !listaUsuario.isEmpty
            || !lote.sesion.vacios
            || (cerrarAppsAuto && !appsActivas.isEmpty)
            || (detenerGradleAuto && lote.gradle != nil)
            || bytesMobileAsset > 0
            || bytesFSPurgeable > 0
            || bytesSpotlightCD > 0
            || bytesCoreSpotlight > 0
            || requiereContrasena

        return CalculoMaximo(
            archivoSIGA: archivoSIGA,
            nivelesActivos: nivelesActivos,
            plan: plan,
            listaUsuario: listaUsuario,
            appsActivas: appsActivas,
            lote: lote,
            bytesMobileAsset: bytesMobileAsset,
            bytesFSPurgeable: bytesFSPurgeable,
            bytesSpotlightCD: bytesSpotlightCD,
            bytesCoreSpotlight: bytesCoreSpotlight,
            local: local,
            bytesSleepDisponible: bytesSleepDisponible,
            advertenciasSistema: advertencias,
            dependencias: dependencias,
            requiereContrasena: requiereContrasena,
            conCuidado: conCuidado,
            necesitaConfirmarAgresivo: necesitaConfirmarAgresivo,
            tieneAlgoQueHacer: tieneAlgoQueHacer
        )
    }

    private func construirOpciones(_ calc: CalculoMaximo) -> OpcionesMaximo {
        let inf = sistema.informe
        let pd = inf?.purgableDetalle
        let tieneXcode = inf?.tieneXcodeInstalado ?? true
        let modoSpotlightEfectivo: ModoSpotlightMaximo = {
            guard let pd else { return .noTocar }
            switch modoSpotlight {
            case .noTocar: return .noTocar
            case .conservadorU3: return pd.spotlightUrgencia3 > 0 ? .conservadorU3 : .noTocar
            case .completoU4: return pd.spotlightUrgencia4 > 0 ? .completoU4 : .noTocar
            }
        }()
        let apps = incluirOptRoot ? (calc.local.optimizacion?.apps ?? []).compactMap {
            OptimizadorAppsRoot.identidadAprobada($0.ruta)
        } : []
        let servicios = incluirRootSistema ? calc.local.servicios.compactMap {
            OptimizadorAppsRoot.identidadAprobada($0.id)
        } : []
        let cltOptDisponible = (calc.local.optimizacion?.ahorroCLT ?? 0) > 0
        return OpcionesMaximo(
            elementosUsuario: calc.listaUsuario,
            appsACerrar: cerrarAppsAuto ? calc.appsActivas : [],
            nivelesApps: calc.nivelesActivos,
            bloqueoGradle: detenerGradleAuto ? calc.lote.gradle : nil,
            activarEscudoBrave: activarEscudoBraveAuto && !appsSaltadas.contains("com.brave.browser"),
            activarGuardianAutoCerrar: GuardianDisco.compartido.autoAlCerrarApps,
            purgarMobileAssetU4: purgarMobileAssetU4 && !tieneXcode && (pd?.mobileAssetUrgencia4 ?? 0) > 0,
            bytesMobileAssetU4: pd?.mobileAssetUrgencia4 ?? 0,
            purgarFSPurgeableU3: purgarFSPurgeableU3 && ((pd?.fspurgeable ?? 0) + (pd?.appContainers ?? 0)) > 0,
            bytesFSPurgeableU3: (pd?.fspurgeable ?? 0) + (pd?.appContainers ?? 0),
            modoSpotlight: modoSpotlightEfectivo,
            bytesSpotlightU3: pd?.spotlightUrgencia3 ?? 0,
            bytesSpotlightU4: pd?.spotlightUrgencia4 ?? 0,
            reconstruirCoreSpotlight: reconstruirCoreSpotlightAuto && (inf?.coreSpotlight?.inflado == true),
            accionesRoot: incluirRootSistema ? calc.local.acciones : [],
            limpiarServiciosHuerfanos: !servicios.isEmpty,
            optimizarAppsRoot: !apps.isEmpty,
            optimizarCLT: incluirOptRoot && cltOptDisponible,
            desactivarSleepimage: incluirSleepimage && ((inf?.sleepimage ?? 0) > 0),
            appsAprobadas: apps,
            serviciosAprobados: servicios,
            conservarInstalaciones: conservarInstalaciones,
            archivoSIGA: calc.archivoSIGA,
            objetivo: guardian.metaBytes,
            cierresDeSesion: calc.lote.sesion
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if orquestador.enMarcha {
                ProgresoMaximoView(orquestador: orquestador)
            } else if let res = orquestador.resumen {
                ResumenMaximoView(
                    resumen: res,
                    appleIntelligenceBytes: sistema.informe?.componentesCondicionales.first { $0.id == .appleIntelligence }?.bytesCondicionales ?? 0,
                    volverAConfigurar: {
                        archivarSIGA = false
                        adicional = nil
                        avisoAdicional = "La limpieza anterior ha cambiado las cachés."
                        confirmacionSistema = []
                        dependenciasConfirmadas = []
                        orquestador.limpiarResumen()
                    },
                    cerrar: {
                        orquestador.limpiarResumen()
                        cerrar()
                    }
                )
            } else if almacen.limpiando {
                ProgresoLimpieza()
            } else {
                vistaConfiguracion(calcular())
            }
        }
        .padding(24)
        .frame(width: 700)
        .interactiveDismissDisabled(orquestador.enMarcha || almacen.limpiando || sistema.algunaAccionActiva)
        .onChange(of: incluirRootSistema) { _, _ in confirmacionSistema = [] }
        .onChange(of: conservarInstalaciones) { _, _ in dependenciasConfirmadas = [] }
        .onChange(of: sistema.informe?.purgableDetalle?.spotlightUrgencia4, initial: true) { _, _ in
            if !cambioSpotlightManual && !orquestador.enMarcha {
                modoSpotlight = .sugerido(sistema.informe?.purgableDetalle)
            }
        }
        .task {
            almacen.comprobarAppsAbiertas()
            sistema.medirSiHaceFalta(papelera: almacen.tamanoPapelera)
            let tieneBrave = await Task.detached(priority: .utility) { EscudosPreventivos.braveInstalado }.value
            braveInstalado = tieneBrave
        }
        .task(id: orquestador.enMarcha) {
            guard !orquestador.enMarcha, orquestador.resumen == nil else { return }
            if UserDefaults.standard.object(forKey: HuellaMaximo.clave) != nil {
                let valores = await Task.detached(priority: .utility) { HuellaMaximo.medir().crecimiento() }.value
                if !Task.isCancelled { crecimientos = valores }
            }
        }
        .onChange(of: sistema.informe?.accionesRootExtras, initial: true) { _, extras in
            guard !intentoMedicion, let extras, !extras.isEmpty, !Rutas.casaDePrueba else { return }
            consultarCaches()
        }
        .task(id: orquestador.resumen?.libreDespues) {
            // No añadir rutas fuera del inventario ni modificar el lote ya confirmado.
            // Una compilación puede terminar mientras se revisa esta hoja.
            var primera = true
            while !Task.isCancelled && orquestador.resumen == nil {
                if !orquestador.enMarcha {
                    let nueva = await Task.detached(priority: .utility) { InfoDisco.actual() }.value
                    if !Task.isCancelled && !orquestador.enMarcha && orquestador.resumen == nil && nueva.libre > 0 {
                        almacen.disco = nueva
                        if let medida = adicional, Date().timeIntervalSince(medida.fecha) > MedicionAdicional.fechaLimite {
                            adicional = nil
                            avisoAdicional = "Vuelve a medir las cachés protegidas para incluirlas."
                        }
                        if !primera && !almacen.ocupado && !almacen.comprobando {
                            almacen.comprobarAppsAbiertas()
                        }
                        primera = false
                    }
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    /// Una consulta por apertura de la hoja. Cancelar mantiene disponibles
    /// las acciones que no dependen de esta medición y evita volver a pedirla.
    private func consultarCaches() {
        guard !midiendoAdicional, !orquestador.enMarcha, !almacen.limpiando,
              !sistema.algunaAccionActiva, orquestador.resumen == nil else { return }
        intentoMedicion = true
        midiendoAdicional = true
        avisoAdicional = nil
        Task {
            let lectura = await Task.detached(priority: .utility) { MedicionAdicional.leer() }.value
            adicional = lectura
            midiendoAdicional = false
            confirmacionSistema = []
            if let lectura {
                let hay = sistema.informe?.accionesRootExtras.contains { lectura.bytes($0) > 0 } == true
                avisoAdicional = hay ? nil : "Sin ahorro adicional confirmado en las cachés protegidas."
            } else {
                avisoAdicional = "Sin acceso a las cachés protegidas. Se excluyen de la suma."
            }
        }
    }

    @ViewBuilder
    private func vistaConfiguracion(_ calc: CalculoMaximo) -> some View {
        EncabezadoLocalMaximo(local: calc.local, libreActual: almacen.disco.libre,
                             apps: cerrarAppsAuto ? calc.appsActivas.map(\.nombre) : [],
                             proyectos: calc.lote.sesion.proyectos,
                             gradle: detenerGradleAuto && calc.lote.gradle != nil,
                             requiereContrasena: calc.requiereContrasena,
                             midiendo: (sistema.midiendo && sistema.informe == nil) || sistema.midiendoRoot || midiendoAdicional)
        ScrollView {
            bloquesConfiguracion(calc)
        }
        .frame(maxHeight: min(altoLista, max(180, (NSScreen.main?.visibleFrame.height ?? 900) - 410)))
        pieAcciones(calc)
    }

    private func bloquesConfiguracion(_ calc: CalculoMaximo) -> some View {
        let inf = sistema.informe
        let tieneXcode = inf?.tieneXcodeInstalado ?? true
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Label("Usuario  \(Formato.bytes(calc.local.usuario))", systemImage: "person")
                if calc.local.sistema > 0 {
                    Label("Sistema  \(Formato.bytes(calc.local.sistema))", systemImage: "gearshape")
                }
                if calc.local.compresion > 0 {
                    Label("Optimización  \(Formato.bytes(calc.local.compresion))", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                Spacer()
            }
            .monospacedDigit().font(.caption).foregroundStyle(.secondary)
            bloqueSistemaRoot(calc)
            if midiendoAdicional {
                Label("Consultando solo el tamaño de las cachés protegidas…", systemImage: "key.fill")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let avisoAdicional {
                HStack {
                    Text(avisoAdicional).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if adicional == nil {
                        Button("Volver a medir con contraseña") { consultarCaches() }
                            .controlSize(.small).disabled(sistema.algunaAccionActiva)
                    }
                }
            }
            AvisosDesarrolloMaximo(notas: almacen.indice?.notas ?? [], crecimientos: crecimientos,
                                   protegidas: almacen.appsProtegidas.filter { nombre in
                                       !calc.lote.sesion.activas.contains { $0.bloqueo.nombre == nombre }
                                   },
                                   fuera: calc.plan.fuera)
            DetalleMaximo(lote: calc.lote, visibles: almacen.visibles)
            OpcionesDesarrolloMaximo(
                lote: calc.lote, visibles: almacen.visibles,
                resultados: calc.plan.nunca.filter { ArchivosMaximo.opcional($0) && !calc.lote.excluidos.contains($0.id) },
                notas: almacen.indice?.notas ?? [], comprimir: conSinBorrar,
                archivoSIGA: almacen.propuestaSIGA, copiasSIGA: almacen.indice?.copiasSIGA ?? [],
                archivarSIGA: $archivarSIGA,
                conservarInstalaciones: $conservarInstalaciones,
                conservarBun: $conservarBun, seleccion: $resultadosPruebas
            )
            if let diferencia = LoteMaximo.cambioDesdeAnterior(actual: almacen.disco.libre) {
                let signo = diferencia < 0 ? "−" : "+"
                Label("Cambio en el espacio libre desde el último Máximo  \(signo)\(Formato.bytes(abs(diferencia)))",
                      systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if calc.lote.bytesAPFS > 0 {
                Label("APFS · \(Formato.bytes(calc.lote.bytesAPFS)) incluidos solo al retirar juntas las últimas referencias. Se cuentan una vez.", systemImage: "link")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if calc.lote.bytesPapelera > 0 {
                Label("\(Formato.bytes(calc.lote.bytesPapelera)) a la Papelera, fuera del ahorro inmediato.", systemImage: "trash")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !calc.lote.omitidosPorMeta.isEmpty {
                Label("La meta permite omitir \(calc.lote.omitidosPorMeta.count) acciones del lote.", systemImage: "target")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if calc.lote.reservados > 0 {
                Label("Elementos omitidos por protección o falta de ahorro adicional · \(calc.lote.reservados)", systemImage: "hand.raised")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Las purgas y el mantenimiento de macOS se miden al terminar. No se suman a la previsión.")
                .font(.caption).foregroundStyle(.secondary)
            // 1. Bloques estándar de usuario (regenera, sinBorrar, cuesta, aMano).
            BloqueMaximo(
                icono: "arrow.triangle.2.circlepath",
                titulo: "Se regenera solo o ya no se usa",
                explicacion: "Lo mismo que marca el modo normal: cachés, temporales, intermedios de compilación y versiones que ya nada usa."
                    + (PlanMaximo.borraSalidas(calc.plan.regenera) ? " De los proyectos que no tocas hace más de un mes se borra también lo que entregas y sus informes." : ""),
                elementos: calc.plan.regenera,
                color: .green
            )
            BloqueMaximo(
                icono: "rectangle.compress.vertical",
                titulo: "Sin borrar nada: comprimir (LZFSE), unir copias y compactar",
                explicacion: "Compresión transparente nativa APFS LZFSE, clones APFS para copias idénticas y empaquetado de historial git. Todos los archivos siguen en su sitio y se leen igual.",
                elementos: calc.plan.sinBorrar,
                color: .blue,
                incluir: $conSinBorrar
            )
            BloqueMaximo(
                icono: "arrow.down.circle",
                titulo: "Se vuelve a descargar o a recompilar",
                explicacion: "No se pierde nada, pero cuesta algo: volver a descargar dependencias o copias de iCloud, compilar desde cero o rehacer temporales recientes.",
                elementos: calc.plan.cuesta,
                color: .orange,
                incluir: $conCoste
            )
            if !calc.plan.aMano.isEmpty {
                BloqueMaximo(
                    icono: "hand.point.up.left",
                    titulo: "Lo que marcaste tú",
                    explicacion: "Lo que no es Seguro va siempre a la Papelera (puedes deshacerlo) o no borra nada; lo Seguro se elimina al instante.",
                    elementos: calc.plan.aMano,
                    color: .purple,
                    incluir: $conAMano
                )
            }

            // 2. Apps abiertas (cierre suave ⌘Q + reapertura automática) + Escudo Brave + Gradle.
            if !calc.appsActivas.isEmpty || !appsSaltadas.isEmpty || braveInstalado {
                TarjetaAppsYEscudoMaximo(
                    apps: calc.appsActivas,
                    bytesApps: calc.lote.bytesApps,
                    saltadas: $appsSaltadas,
                    braveInstalado: braveInstalado,
                    cerrarAppsAuto: $cerrarAppsAuto,
                    activarEscudoBraveAuto: $activarEscudoBraveAuto
                )
            }
            ForEach(calc.lote.sesion.proyectos, id: \.raiz) { proyecto in
                HStack {
                    Label("Detener \(proyecto.descripcion) en \(proyecto.nombre)", systemImage: "terminal")
                        .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Omitir") { proyectosSaltados.insert(proyecto.raiz) }.controlSize(.small)
                }
            }
            if !proyectosSaltados.isEmpty {
                Button("Volver a incluir los procesos omitidos") { proyectosSaltados.removeAll() }
                    .controlSize(.small)
            }
            if calc.lote.gradle != nil || almacen.bloqueoGradle?.compilando == true {
                TarjetaGradleBloqueo(niveles: calc.nivelesActivos, incluirEnMaximo: $detenerGradleAuto, permitido: calc.lote.gradle)
            }

            if inf == nil && sistema.midiendo {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Analizando espacio purgable (CacheDelete), apps del sistema (Word/PowerPoint/CLT) y componentes de Xcode…")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
            }

            // 3. Espacio purgable de macOS (CacheDelete, sin contraseña) + CoreSpotlight.
            if inf?.purgableDetalle != nil || inf?.coreSpotlight?.inflado == true {
                TarjetaCacheDeleteMaximo(
                    purgable: inf?.purgableDetalle,
                    coreSpotlight: inf?.coreSpotlight,
                    tieneXcodeInstalado: tieneXcode,
                    purgarMobileAssetU4: $purgarMobileAssetU4,
                    purgarFSPurgeableU3: $purgarFSPurgeableU3,
                    modoSpotlight: Binding(get: { modoSpotlight }, set: {
                        cambioSpotlightManual = true
                        modoSpotlight = $0
                    }),
                    reconstruirCoreSpotlightAuto: $reconstruirCoreSpotlightAuto
                )
            }

            // 4. Opt-In: Herramientas huérfanas, restos de apps borradas y zips extraídos (Papelera).
            if !calc.plan.optInHuerfanos.isEmpty {
                BloqueMaximo(
                    icono: "archivebox",
                    titulo: "Opt-In: Herramientas huérfanas, restos de apps borradas y zips extraídos (Papelera)",
                    explicacion: "Restos verificados de apps desinstaladas, SDKs/herramientas sin uso y carpetas ya respaldadas por su .zip. Todo va a la Papelera (100 % recuperable) y nunca incluye archivos personales ni emuladores.",
                    elementos: calc.plan.optInHuerfanos,
                    color: .teal,
                    incluir: $incluirOptIn
                )
            }


            // 6. Apps y entornos opcionales a la Papelera.
            if !calc.plan.agresivos.isEmpty {
                BloqueMaximo(
                    icono: "flame.fill",
                    titulo: "Apps y entornos opcionales a la Papelera",
                    explicacion: "Apps sin uso (Word, PowerPoint, Zoom…) y entornos pesados recreables. Siempre van a la Papelera para que puedas deshacerlo; requiere confirmación explícita abajo.",
                    elementos: calc.plan.agresivos,
                    color: .red,
                    incluir: $incluirAgresivos
                )
            }

            // 7. Componentes SIP de Xcode (Bug #7: liberable + quiza, sin doble conteo ni falsas promesas de CodeLM).
            if !recursosXcode.isEmpty {
                TarjetaComponentesXcode(
                    recursos: recursosXcode,
                    tieneXcodeInstalado: tieneXcode
                ) {
                    almacen.seccion = .sistema
                    cerrar()
                }
            }

            // 8. Tarjeta asistida Apple Intelligence (Categoría C).
            if let aiBytes = inf?.componentesCondicionales.first(where: { $0.id == .appleIntelligence })?.bytesCondicionales, aiBytes > 0 {
                TarjetaAppleIntelligenceAsistida(bytes: aiBytes) {
                    almacen.seccion = .sistema
                    cerrar()
                }
            }

            // 9. Dictado/voces, escudos preventivos y listas aparte.
            if !recursosDictadoYVoces.isEmpty {
                TarjetaDictadoYVoces(recursos: recursosDictadoYVoces) {
                    almacen.seccion = .sistema
                    cerrar()
                }
            }
            TarjetaEscudos160GB(libre: almacen.disco.libre)
            ListaAparte(
                icono: "xmark.shield",
                titulo: "No lo marco: puede ser valioso o no se puede recuperar",
                explicacion: "Revisar y Cuidado: tus archivos, proyectos con algo que no se regenera, historiales, emuladores con datos… Nunca lo marco solo. Lo que no es Seguro y no puede ir a la Papelera se limpia aparte con «Limpiar».",
                elementos: calc.plan.nunca.filter { !ArchivosMaximo.opcional($0) },
                razon: { el in
                    el.seleccionado && PlanMaximo.sinPapelera(el)
                        ? "Marcado, pero no pasa por la Papelera: hazlo con «Limpiar»"
                        : el.avisos.first?.etiqueta ?? el.motivos.first?.etiqueta ?? ""
                }
            ) { el in
                almacen.irA(el)
                cerrar()
            }
            ListaAparte(
                icono: "clock",
                titulo: "Se queda fuera por ahora",
                explicacion: "Es Seguro, pero algo lo está usando, cambió hace muy poco, tiene algún aviso, no lo marco solo o lo desmarcaste tú.",
                elementos: calc.plan.fuera,
                razon: PlanMaximo.porQueFuera
            ) { el in
                almacen.irA(el)
                cerrar()
            }
        }
    }

    @ViewBuilder
    private func bloqueSistemaRoot(_ calc: CalculoMaximo) -> some View {
        let local = calc.local
        if !local.acciones.isEmpty || !local.servicios.isEmpty || local.optimizacion != nil || calc.bytesSleepDisponible > 0 {
            TarjetaSistemaUnificadoMaximo(
                serviciosCount: local.servicios.count, opt: local.optimizacion,
                partesSistema: local.partes,
                bytesRootSistemaDisponible: local.sistemaDisponible,
                bytesOptRootDisponible: local.optimizacion?.ahorroTotal ?? 0,
                bytesSleepDisponible: calc.bytesSleepDisponible,
                incluirRootSistema: $incluirRootSistema,
                incluirOptRoot: $incluirOptRoot,
                incluirSleepimage: $incluirSleepimage,
                verEnSistema: { almacen.seccion = .sistema; cerrar() }
            )
        }
    }

    private func pieAcciones(_ calc: CalculoMaximo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            avisos
            if !calc.advertenciasSistema.isEmpty {
                Toggle(isOn: Binding(get: { confirmacionSistema == calc.advertenciasSistema },
                                     set: { confirmacionSistema = $0 ? calc.advertenciasSistema : [] })) {
                    Text("Acepto el borrado definitivo de \(Formato.lista(calc.advertenciasSistema)).")
                        .font(.caption.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
            }
            if !calc.dependencias.isEmpty {
                Toggle("Acepto retirar las dependencias seleccionadas de Node. Tendré que reinstalarlas.",
                    isOn: Binding(get: { dependenciasConfirmadas == calc.dependencias },
                                  set: { dependenciasConfirmadas = $0 ? calc.dependencias : [] }))
                    .font(.caption.weight(.medium)).toggleStyle(.checkbox)
            }
            if !calc.lote.sesion.vacios {
                Toggle(isOn: Binding(get: { cierresConfirmados == calc.lote.sesion },
                                     set: { cierresConfirmados = $0 ? calc.lote.sesion : .init() })) {
                    Text("Autorizo detener \(calc.lote.sesion.descripcion). Las tareas en curso pueden interrumpirse.")
                        .font(.caption.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
            }
            if calc.conCuidado {
                HStack(alignment: .center, spacing: 8) {
                    Toggle("", isOn: $entendido).toggleStyle(.checkbox).labelsHidden()
                    Text("Revisé lo marcado como «Cuidado» y quiero moverlo a la Papelera")
                        .font(.callout.weight(.medium))
                }
            }
            if calc.necesitaConfirmarAgresivo {
                HStack(alignment: .center, spacing: 8) {
                    Toggle("", isOn: $entendidoAgresivo).toggleStyle(.checkbox).labelsHidden()
                    Text("Acepto mover apps sin uso y entornos pesados a la Papelera (\(Formato.bytes(Totales.sumaSinRepetir(calc.plan.agresivos))))")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.red)
                }
            }
            HStack(spacing: 10) {
                if almacen.comprobando {
                    ProgressView().controlSize(.small)
                    Text("Comprobando qué está en uso…").font(.caption).foregroundStyle(.secondary)
                } else if !almacen.capturaFiable {
                    Text("No se pudo comprobar el uso. Reintentando…").font(.caption).foregroundStyle(.orange)
                } else {
                    Text("Uso y espacio actualizados cada 15 s").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancelar") { cerrar() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(orquestador.enMarcha || sistema.algunaAccionActiva)
                Button(role: .destructive) {
                    guard calc.lote.sesion == cierresConfirmados || calc.lote.sesion.vacios else { return }
                    let opciones = construirOpciones(calc)
                    cierresConfirmados = .init()
                    orquestador.ejecutar(opciones, almacen: almacen)
                } label: {
                    HStack(spacing: 6) {
                        Text("Liberar al máximo")
                        if calc.requiereContrasena {
                            Text("1 contraseña")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.22), in: Capsule())
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(
                    !calc.tieneAlgoQueHacer || midiendoAdicional
                    || almacen.disco.libre >= guardian.metaBytes
                    || almacen.comprobando
                    || !almacen.capturaFiable
                    || orquestador.enMarcha
                    || sistema.algunaAccionActiva
                    || (!calc.advertenciasSistema.isEmpty && confirmacionSistema != calc.advertenciasSistema)
                    || (!calc.dependencias.isEmpty && dependenciasConfirmadas != calc.dependencias)
                    || (!calc.lote.sesion.vacios && cierresConfirmados != calc.lote.sesion)
                    || (calc.conCuidado && !entendido)
                    || (calc.necesitaConfirmarAgresivo && !entendidoAgresivo)
                )
                .help("Hay que hacer clic: ejecuta en orden todas las fases seleccionadas sin tocar datos personales ni Apple Intelligence")
            }
        }
    }

    private var avisos: some View {
        VStack(alignment: .leading, spacing: 4) {
            if modoSpotlight == .completoU4 && (sistema.informe?.purgableDetalle?.spotlightUrgencia4 ?? 0) > 0 {
                Label("Spotlight completo puede dejar búsquedas incompletas mientras reconstruye el índice. El espacio puede volver a ocuparse.",
                      systemImage: "magnifyingglass").font(.caption).foregroundStyle(.orange)
            }
            Label("El borrado de cachés seguras es definitivo. Los elementos de revisión y las apps van a la Papelera. Guarda tu trabajo antes del cierre de apps.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
            if almacen.instantaneas > 0 {
                Label("Hay \(almacen.instantaneas == 1 ? "1 instantánea local" : "\(almacen.instantaneas) instantáneas locales") de Time Machine: lo que borres seguirá ocupando hasta que caduquen.",
                      systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }
}

/// Un nivel de «Liberar al máximo»: qué es, cuánto libera, algunos de sus elementos y lo que cuesta. Con `incluir`, se
/// puede quitar; sin él, va siempre.
private struct AvisosDesarrolloMaximo: View {
    let notas: [NotaGrande]
    let crecimientos: [String]
    let protegidas: [String]

    let fuera: [Elemento]

    var body: some View {
        let tareas = Set(fuera.compactMap { item -> String? in
            guard item.marcable, item.abiertoAhora, !item.desmarcadoAMano,
                  case .proyecto(let proyecto, _) = item.enUso,
                  let proceso = item.usadoPor else { return nil }
            return "\(proyecto) (\(proceso))"
        }).sorted()
        if !protegidas.isEmpty {
            Label("Se mantienen abiertas por actividad · \(protegidas.joined(separator: ", ")). Sus archivos quedan fuera.",
                  systemImage: "shield.lefthalf.filled")
                .font(.callout.weight(.medium)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if !tareas.isEmpty {
            Label("Proyectos en uso · \(tareas.prefix(3).joined(separator: ", ")). También quedan fuera sus bloques compartidos. La previsión se revisará automáticamente.",
                  systemImage: "hammer")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        let espera = notas.filter {
            $0.titulo == SesionAndroidTemporal.tituloActivo || $0.titulo == SesionAndroidTemporal.tituloReciente
                || ($0.categoria == .proyectos && $0.titulo.hasPrefix("En espera · "))
        }.sorted { $0.bytes > $1.bytes }
        if !crecimientos.isEmpty {
            Label("Crecieron desde el último Máximo · " + crecimientos.joined(separator: " · "),
                  systemImage: "chart.line.uptrend.xyaxis")
                .font(.caption).foregroundStyle(.secondary)
        }
        if !espera.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Label("En uso o en espera al analizar · fuera del ahorro", systemImage: "clock")
                    .foregroundStyle(.orange).font(.callout.weight(.semibold))
                ForEach(espera.prefix(3), id: \.self) { nota in
                    Text("\(nota.titulo) · \(Formato.bytes(nota.bytes)) en disco").font(.caption.weight(.medium))
                    Text(nota.texto).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if espera.count > 3 { Text("Y \(espera.count - 3) grupos más en sus categorías.").font(.caption) }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

private struct BloqueMaximo: View {
    let icono: String
    let titulo: String
    let explicacion: String
    let elementos: [Elemento]
    var color: Color = .accentColor
    var incluir: Binding<Bool>? = nil

    var body: some View {
        if !elementos.isEmpty {
            let incluido = incluir?.wrappedValue ?? true
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let incluir {
                        Toggle("", isOn: incluir).toggleStyle(.checkbox).labelsHidden()
                    } else {
                        Image(systemName: "checkmark.square.fill").foregroundStyle(.tint)
                            .help("Siempre se incluye: es lo que marca el modo normal")
                    }
                    Label(titulo, systemImage: icono).font(.callout.weight(.semibold))
                    Spacer()
                    Text(Formato.bytes(Totales.sumaSinRepetir(elementos)))
                        .font(.callout.weight(.semibold).monospacedDigit())
                        .foregroundStyle(incluido ? .primary : .secondary)
                }
                Text(explicacion).font(.caption).foregroundStyle(.secondary)
                Text("\(elementos.count) \(elementos.count == 1 ? "elemento" : "elementos"): \(Formato.listaCorta(elementos.map(\.nombre), maximo: 4))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    .help(Formato.listaCorta(elementos.map(\.nombre), maximo: 20))
                ForEach(PlanMaximo.costes(elementos), id: \.self) { coste in
                    Label(coste, systemImage: "info.circle").font(.caption).foregroundStyle(.primary.opacity(0.8))
                }
            }
            .padding(10)
            .background(color.opacity(incluido ? 0.09 : 0.03), in: RoundedRectangle(cornerRadius: 8))
            .opacity(incluido ? 1 : 0.6)
        }
    }
}

private struct EncabezadoLocalMaximo: View {
    let local: LimpiezaLocal
    let libreActual: Int64
    let apps: [String]
    let proyectos: [BloqueoProyecto]
    let gradle: Bool
    let requiereContrasena: Bool
    let midiendo: Bool

    @ObservedObject private var guardian = GuardianDisco.compartido

    var body: some View {
        let faltan = max(0, guardian.metaBytes - local.libre)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "bolt.circle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(local.tituloSesion)
                        .font(.title2.weight(.bold))
                        .monospacedDigit()
                    HStack(spacing: 6) {
                        Text("Espacio libre · \(LimpiezaLocal.gb(libreActual)) → \(LimpiezaLocal.gb(local.libre))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        if faltan == 0 {
                            Label("\(guardian.metaGB) GB previstos", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                        } else {
                            Text("Faltan \(Formato.bytes(faltan))")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    Picker("Meta de espacio libre", selection: $guardian.metaGB) {
                        ForEach(GuardianDisco.metasSugeridasGB, id: \.self) { gb in
                            Text("Meta de \(gb) GB").tag(gb)
                        }
                        if !GuardianDisco.metasSugeridasGB.contains(guardian.metaGB) {
                            Text("Meta de \(guardian.metaGB) GB").tag(guardian.metaGB)
                        }
                    }
                    .labelsHidden().frame(width: 142).controlSize(.small)
                    Text(requiereContrasena ? "Con autorización" : "Sin contraseña")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(requiereContrasena ? .teal : .green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        (requiereContrasena ? Color.teal : Color.green).opacity(0.14),
                        in: Capsule()
                    )
                }
            }
            if midiendo {
                Text("Midiendo las cachés del sistema…").font(.callout).foregroundStyle(.secondary)
            } else {
                let tareas = proyectos.flatMap { $0.procesos.map { Rutas.nombre($0.ruta) } }
                let cierres = apps + tareas + (gradle ? ["Gradle"] : [])
                if !cierres.isEmpty {
                    Label("Requiere cerrar \(Formato.lista(cierres)). Se omite lo que siga en uso.",
                          systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Progreso en vivo del pipeline de 7 fases de `OrquestadorMaximo`.
private struct ProgresoMaximoView: View {
    @ObservedObject var orquestador: OrquestadorMaximo

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(orquestador.deteniendo ? "Deteniendo de forma segura…" : "Liberando al máximo…")
                        .font(.title2.weight(.bold))
                    Text("Fase \(orquestador.faseActual) de \(orquestador.totalFases)")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Text("\(Int((orquestador.progreso * 100).rounded())) %")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: orquestador.progreso, total: 1.0)
                .progressViewStyle(.linear)
            VStack(alignment: .leading, spacing: 2) {
                Text(orquestador.mensaje)
                    .font(.callout.weight(.semibold))
                    .lineLimit(2)
                if !orquestador.detalle.isEmpty {
                    Text(orquestador.detalle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            if !orquestador.fasesCompletadas.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(orquestador.fasesCompletadas) { fase in
                            FilaFaseMaximo(fase: fase)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
            HStack {
                Text("Al detener, termino la operación atómica en curso y reabro tus apps automáticamente.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Detener") { orquestador.detener() }
                    .disabled(orquestador.deteniendo)
            }
        }
    }
}

/// Resumen final honesto tras completar o detener `OrquestadorMaximo`.
private struct ResumenMaximoView: View {
    let resumen: ResumenEjecucionMaximo
    let appleIntelligenceBytes: Int64
    let volverAConfigurar: () -> Void
    let cerrar: () -> Void

    @ObservedObject private var guardian = GuardianDisco.compartido

    var body: some View {
        let faltan = max(0, resumen.objetivo - resumen.libreDespues)
        let metaFinal = resumen.objetivo / 1_000_000_000
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: resumen.detenido ? "stop.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(resumen.detenido ? .orange : .green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(!resumen.medicionValida ? "No se pudo verificar el espacio final" :
                         resumen.paradaPorObjetivo ? "Se detuvo al alcanzar la meta" :
                         resumen.detenido ? "Liberación detenida de forma segura" :
                         resumen.fases.contains { !$0.exito && !$0.omitido } ? "Limpieza terminada con avisos" : "Limpieza terminada")
                        .font(.title2.weight(.bold))
                    Text("Limpieza local · Meta de \(metaFinal) GB")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if resumen.medicionValida {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Espacio libre real")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(Formato.bytes(resumen.libreAntes)) → \(Formato.bytes(resumen.libreDespues))")
                            .font(.title3.weight(.bold).monospacedDigit())
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(resumen.libreDespues < resumen.libreAntes
                             ? "−\(Formato.bytes(resumen.libreAntes - resumen.libreDespues)) libres"
                             : "+\(Formato.bytes(resumen.liberadoReal)) libres")
                            .font(.title3.weight(.bold).monospacedDigit())
                            .foregroundStyle(resumen.libreDespues < resumen.libreAntes ? Color.orange : Color.green)
                        if faltan == 0 {
                            Label("Meta de \(metaFinal) GB alcanzada", systemImage: "checkmark.seal.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                        } else {
                            Text("Faltan \(Formato.bytes(faltan)) para \(metaFinal) GB")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .padding(12)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))

                if resumen.paradaPorObjetivo && !resumen.objetivoAlcanzado {
                    Text("La meta se alcanzó durante la limpieza, pero el espacio volvió a bajar al finalizar.").font(.callout)
                }
            } else {
                Label("Vuelve a analizar el mismo disco para comprobar el resultado.", systemImage: "exclamationmark.triangle")
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let siga = resumen.archivoSIGA {
                        HStack {
                            Label("SIGA · Copia verificada", systemImage: "archivebox.fill").fontWeight(.medium)
                            Spacer()
                            Button("Ver en Finder") { NSWorkspace.shared.activateFileViewerSelecting([siga.archivo]) }
                            Button("Cómo restaurar") { NSWorkspace.shared.open(siga.guia) }
                        }.font(.callout).padding(8)
                    }
                    ForEach(resumen.fases) { fase in
                        FilaFaseMaximo(fase: fase)
                    }
                    if !resumen.appsReabiertas.isEmpty {
                        Label("Apps reabiertas automáticamente: \(Formato.lista(resumen.appsReabiertas)).",
                              systemImage: "arrow.uturn.forward.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                            .padding(.top, 2)
                    }
                    if !resumen.appsNoCerradas.isEmpty {
                        Label("Apps que no se cerraron (no se tocaron sus archivos): \(Formato.lista(resumen.appsNoCerradas)).",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if !resumen.notasRebote.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Qué puede volver a crecer con el uso:")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(resumen.notasRebote, id: \.self) { nota in
                                Label(nota, systemImage: "info.circle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                    }
                    if resumen.medicionValida && faltan > 0 && appleIntelligenceBytes > 0 {
                        TarjetaAppleIntelligenceAsistida(bytes: appleIntelligenceBytes, verEnSistema: nil)
                    }
                }
            }
            .frame(maxHeight: 340)

            HStack {
                Button("Volver a configurar") { volverAConfigurar() }
                Spacer()
                Button("Cerrar") { cerrar() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct FilaFaseMaximo: View {
    let fase: ResultadoFaseMaximo

    var body: some View {
        let colorEstado: Color = fase.omitido ? .secondary : (fase.exito ? .green : .orange)
        let iconoEstado = fase.omitido ? "minus.circle" : (fase.exito ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconoEstado)
                .foregroundStyle(colorEstado)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Label(fase.titulo, systemImage: fase.icono)
                        .font(.caption.weight(.semibold))
                    Spacer()
                    if fase.liberado != 0 {
                        Text((fase.liberado < 0 ? "−" : "+") + Formato.bytes(abs(fase.liberado)))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(fase.liberado < 0 ? Color.orange : Color.green)
                    } else if fase.omitido {
                        Text("Omitida")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if !fase.detalle.isEmpty {
                    Text(fase.detalle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(8)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Bloque unificado para apps abiertas bloqueantes (cierre suave ⌘Q + reapertura) y Escudo Brave (DiskCacheSize 256 MiB).
private struct TarjetaAppsYEscudoMaximo: View {
    let apps: [BloqueoDeApp]
    let bytesApps: Int64
    @Binding var saltadas: Set<String>
    let braveInstalado: Bool
    @Binding var cerrarAppsAuto: Bool
    @Binding var activarEscudoBraveAuto: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !apps.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Toggle("", isOn: $cerrarAppsAuto).toggleStyle(.checkbox).labelsHidden()
                    Label("Apps abiertas (cierre suave ⌘Q y reapertura automática)", systemImage: "macwindow.badge.plus")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.indigo)
                    Spacer()
                    Text(Formato.bytes(bytesApps))
                        .font(.callout.weight(.semibold).monospacedDigit())
                        .foregroundStyle(cerrarAppsAuto ? .primary : .secondary)
                }
                Text("\(Formato.listaCorta(apps.map(\.nombre), maximo: 5)). Se cierran como con ⌘Q (nunca a la fuerza), se limpian sus cachés seguras y se reabren automáticamente al terminar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if cerrarAppsAuto {
                    ForEach(apps) { app in
                        HStack {
                            Text(app.nombre).font(.caption.weight(.medium))
                            if let aviso = app.aviso { Text(aviso).font(.caption2).foregroundStyle(.orange) }
                            Spacer()
                            Button("Saltar") { saltadas.insert(app.id) }.controlSize(.small)
                        }
                    }
                }
            }
            if !saltadas.isEmpty {
                HStack {
                    Text("Omitidas en este lote: \(saltadas.count)").font(.caption)
                    Spacer()
                    Button("Volver a incluirlas") { saltadas.removeAll() }.controlSize(.small)
                }
            }
            if braveInstalado {
                if !apps.isEmpty { Divider() }
                HStack(alignment: .center, spacing: 8) {
                    Toggle("", isOn: $activarEscudoBraveAuto).toggleStyle(.checkbox).labelsHidden()
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Activar Escudo Brave (DiskCacheSize = 256 MiB)")
                            .font(.caption.weight(.semibold))
                        Text("Se aplica con Brave cerrada para que su caché no vuelva a crecer a 1,6+ GB. Cambia una preferencia persistente.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .background(Color.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Bloque de espacio purgable de macOS (`CacheDelete`, 0 contraseñas) y CoreSpotlight (~).
private struct TarjetaCacheDeleteMaximo: View {
    let purgable: DatosDelSistema.DesglosePurgable?
    let coreSpotlight: CoreSpotlightDiagnostico.Estado?
    let tieneXcodeInstalado: Bool
    @Binding var purgarMobileAssetU4: Bool
    @Binding var purgarFSPurgeableU3: Bool
    @Binding var modoSpotlight: ModoSpotlightMaximo
    @Binding var reconstruirCoreSpotlightAuto: Bool

    var body: some View {
        let docsBytes = !tieneXcodeInstalado ? (purgable?.mobileAssetUrgencia4 ?? 0) : 0
        let fsBytes = (purgable?.fspurgeable ?? 0) + (purgable?.appContainers ?? 0)
        let spotBytes: Int64 = {
            guard let purgable else { return 0 }
            switch modoSpotlight {
            case .noTocar: return 0
            case .conservadorU3: return purgable.spotlightUrgencia3
            case .completoU4: return purgable.spotlightUrgencia4
            }
        }()
        let csBytes = (coreSpotlight?.inflado == true && reconstruirCoreSpotlightAuto) ? (coreSpotlight?.ahorroEstimado ?? 0) : 0
        let totalSeleccionado = (purgarMobileAssetU4 ? docsBytes : 0) + (purgarFSPurgeableU3 ? fsBytes : 0) + spotBytes + csBytes

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label("Espacio purgable de macOS (CacheDelete, sin contraseña)", systemImage: "internaldrive.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.cyan)
                Spacer()
                if totalSeleccionado > 0 {
                    Text(Formato.bytes(totalSeleccionado))
                        .font(.callout.weight(.semibold).monospacedDigit())
                }
            }
            if let pd = purgable {
                // 1. Documentación huérfana de Xcode (MobileAsset U4)
                HStack(alignment: .center, spacing: 8) {
                    Toggle("", isOn: $purgarMobileAssetU4)
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(tieneXcodeInstalado || pd.mobileAssetUrgencia4 == 0)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Recursos descargados por macOS (MobileAsset U4)")
                            .font(.caption.weight(.medium))
                        Text(tieneXcodeInstalado
                             ? "Tienes Xcode instalado: no se purga automáticamente para conservar tu documentación offline."
                             : "Opcional. macOS decide qué recursos puede retirar. No se incluyen en el ahorro previsto.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(Formato.bytes(pd.mobileAssetUrgencia4))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                // 2. Cachés purgables del sistema (fspurgeable + contenedores U3)
                HStack(alignment: .center, spacing: 8) {
                    Toggle("", isOn: $purgarFSPurgeableU3)
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(fsBytes == 0)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Cachés purgables del sistema (fspurgeable y contenedores U3)")
                            .font(.caption.weight(.medium))
                        Text("Modelos/cachés ANE y contenedores temporales marcados como purgables por macOS.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(Formato.bytes(fsBytes))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                // 3. Spotlight (ModoSpotlightMaximo)
                HStack(alignment: .center, spacing: 8) {
                    Text("Spotlight (.Spotlight-V100):")
                        .font(.caption.weight(.medium))
                    Picker("Spotlight", selection: $modoSpotlight) {
                        ForEach(ModoSpotlightMaximo.allCases) { m in
                            Text(m.titulo).tag(m)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    Spacer()
                    Text(Formato.bytes(spotBytes))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let cs = coreSpotlight, cs.inflado {
                Divider()
                HStack(alignment: .center, spacing: 8) {
                    Toggle("", isOn: $reconstruirCoreSpotlightAuto).toggleStyle(.checkbox).labelsHidden()
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Reconstruir índice de CoreSpotlight inflado (\(Formato.bytes(cs.bytesFisicos)))")
                            .font(.caption.weight(.medium))
                        Text("Sin contraseña · No borra correos, notas ni mensajes; macOS reindexa en segundo plano.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("~\(Formato.bytes(cs.ahorroEstimado))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(Color.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Bloque unificado de administrador (1 sola contraseña vía `--maximo-root`): sistema, optimización APFS root/CLT y sleepimage.
private struct TarjetaSistemaUnificadoMaximo: View {
    let serviciosCount: Int
    let opt: OptimizadorAppsRoot.Resumen?
    let partesSistema: [String]
    let bytesRootSistemaDisponible: Int64
    let bytesOptRootDisponible: Int64
    let bytesSleepDisponible: Int64
    @Binding var incluirRootSistema: Bool
    @Binding var incluirOptRoot: Bool
    @Binding var incluirSleepimage: Bool
    let verEnSistema: () -> Void

    var body: some View {
        let totalSeleccionado = (incluirRootSistema ? bytesRootSistemaDisponible : 0)
            + (incluirOptRoot ? bytesOptRootDisponible : 0)
            + (incluirSleepimage ? bytesSleepDisponible : 0)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label("Sistema · requiere autorización de administrador", systemImage: "key.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.teal)
                Spacer()
                if totalSeleccionado > 0 {
                    Text(Formato.bytes(totalSeleccionado))
                        .font(.callout.weight(.semibold).monospacedDigit())
                }
            }
            if !partesSistema.isEmpty || serviciosCount > 0 {
                HStack(alignment: .center, spacing: 8) {
                    Toggle("", isOn: $incluirRootSistema).toggleStyle(.checkbox).labelsHidden()
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Borrado definitivo de los elementos indicados")
                            .font(.caption.weight(.medium))
                        let detallePartes = partesSistema + (serviciosCount > 0 ? ["\(serviciosCount) servicios huérfanos en /Library"] : [])
                        Text(Formato.lista(detallePartes))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if bytesRootSistemaDisponible > 0 {
                        Text(Formato.bytes(bytesRootSistemaDisponible))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let opt {
                HStack(alignment: .center, spacing: 8) {
                    Toggle("", isOn: $incluirOptRoot).toggleStyle(.checkbox).labelsHidden()
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Optimización de aplicaciones y herramientas sin borrar datos")
                            .font(.caption.weight(.medium))
                        let partesOpt = [
                            !opt.apps.isEmpty ? Formato.lista(opt.apps.map(\.nombre)) : nil,
                            opt.ahorroClonacion > 0 ? "\(Formato.bytes(opt.ahorroClonacion)) clones CoW" : nil,
                            opt.ahorroCompresion > 0 ? "\(Formato.bytes(opt.ahorroCompresion)) LZFSE" : nil,
                            opt.ahorroCLT > 0 ? "\(Formato.bytes(opt.ahorroCLT)) CommandLineTools (\(Formato.numero(opt.archivosCLT)))" : nil,
                        ].compactMap { $0 }
                        Text("\(partesOpt.joined(separator: " · ")). Verifica firmas criptográficas antes y después.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(Formato.bytes(bytesOptRootDisponible))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if bytesSleepDisponible > 0 {
                HStack(alignment: .center, spacing: 8) {
                    Toggle("", isOn: $incluirSleepimage).toggleStyle(.checkbox).labelsHidden()
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Desactivar hibernación a disco (sleepimage, +\(Formato.bytes(bytesSleepDisponible)), reversible 100 %)")
                            .font(.caption.weight(.medium))
                        Label("Si la batería llega al 0 % estando en reposo, el Mac no guardará la sesión en disco. Reversible desde Datos del sistema.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Text(Formato.bytes(bytesSleepDisponible))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Ver detalle en Datos del sistema") { verEnSistema() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
        }
        .padding(10)
        .background(Color.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Tarjeta asistida Categoría C para Apple Intelligence (no se suma a la proyección automática de 1 clic).
private struct TarjetaAppleIntelligenceAsistida: View {
    let bytes: Int64
    let verEnSistema: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label("Apple Intelligence (opcional, asistido en Ajustes)", systemImage: "sparkles")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.pink)
                Spacer()
                Text("~\(Formato.bytes(bytes))")
                    .font(.callout.weight(.semibold).monospacedDigit())
            }
            Text("El tamaño instalado no garantiza espacio recuperable. macOS 27 gestiona funciones individuales y puede conservar los modelos aunque se desactiven.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button {
                    VistaSistema.abrir(.ajustes(DatosDelSistema.ajustesAppleIntelligence))
                } label: {
                    Label("Abrir Apple Intelligence y Siri", systemImage: "gearshape")
                }
                .buttonStyle(.borderedProminent)
                .tint(.pink)
                .controlSize(.small)
                if let verEnSistema {
                    Button("Ver en Datos del sistema") { verEnSistema() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .padding(.top, 2)
        }
        .padding(10)
        .background(Color.pink.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Detiene suavemente (`SIGTERM`) los daemons ociosos de Gradle/Kotlin en segundo plano y limpia sus cachés seguras.
private struct TarjetaGradleBloqueo: View {
    @EnvironmentObject var almacen: Almacen
    let niveles: Set<NivelMarcado>
    var incluirEnMaximo: Binding<Bool>? = nil
    var permitido: BloqueoDeGradle? = nil

    var body: some View {
        let bloqueo = permitido ?? almacen.bloqueoGradle
        let lista = bloqueo.map { b in
            almacen.elementos.filter { b.elementos.contains($0.id) && niveles.contains($0.nivel) }
        } ?? []
        let bytes = Totales.sumaSinRepetir(lista)
        if bloqueo != nil || almacen.mensajeGradle != nil {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let incluirEnMaximo, let b = bloqueo, !b.compilando {
                        Toggle("", isOn: incluirEnMaximo).toggleStyle(.checkbox).labelsHidden()
                    }
                    Label("Gradle en segundo plano bloquea cachés", systemImage: "cpu")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.orange)
                    Spacer()
                    if bytes > 0 {
                        Text(Formato.bytes(bytes))
                            .font(.callout.weight(.semibold).monospacedDigit())
                    }
                }
                if let b = bloqueo {
                    let vers = b.versiones.isEmpty ? "Gradle" : "Gradle \(b.versiones.joined(separator: ", "))"
                    if b.compilando {
                        Text("Hay una compilación activa de \(vers) ahora mismo. Espera a que termine antes de limpiar sus cachés.")
                            .font(.caption).foregroundStyle(.orange)
                    } else {
                        Text("\(vers) mantiene \(b.pids.count) \(b.pids.count == 1 ? "daemon ocioso" : "daemons ociosos") en memoria reteniendo \(Formato.listaCorta(lista.map(\.nombre), maximo: 3)). Al detenerlos con SIGTERM suave (nunca forzado), sus cachés se liberan al instante.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let msg = almacen.mensajeGradle {
                    Label(msg, systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(.green)
                }
                if incluirEnMaximo == nil, let b = bloqueo, !lista.isEmpty {
                    HStack(spacing: 8) {
                        Button {
                            almacen.detenerGradleYLimpiar(niveles: niveles)
                        } label: {
                            Label(almacen.cerrandoGradle
                                  ? "Deteniendo Gradle…"
                                  : "Detener Gradle ahora (\(Formato.bytes(bytes)))",
                                  systemImage: "stop.circle.fill")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(b.compilando || almacen.ocupado || almacen.cerrandoGradle)
                        if almacen.cerrandoGradle { ProgressView().controlSize(.small) }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(10)
            .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// Acceso directo a Dictado sin conexión y Voces de Siri/Accesibilidad (sin desactivar Apple Intelligence).
private struct TarjetaDictadoYVoces: View {
    let recursos: [DatosDelSistema.Recurso]
    let verEnSistema: () -> Void

    var body: some View {
        let total = recursos.reduce(Int64(0)) { $0 + $1.liberable + $1.quiza }
        let partes = recursos.map { "\($0.titulo) (\(Formato.bytes($0.liberable + $0.quiza)))" }
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label("Dictado y voces de macOS sin usar (sin tocar Apple Intelligence)", systemImage: "waveform")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.purple)
                Spacer()
                Text(Formato.bytes(total))
                    .font(.callout.weight(.semibold).monospacedDigit())
            }
            Text("\(Formato.lista(partes)). Protegidos por SIP: desactiva el dictado en idiomas que no uses o borra voces adicionales desde Ajustes del Sistema sin desactivar Apple Intelligence.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button {
                    VistaSistema.abrir(.ajustes(DatosDelSistema.ajustesTeclado))
                } label: {
                    Label("Teclado y Dictado", systemImage: "keyboard")
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .controlSize(.small)
                Button {
                    VistaSistema.abrir(.ajustes(DatosDelSistema.ajustesAccesibilidad))
                } label: {
                    Label("Voces y Accesibilidad", systemImage: "speaker.wave.2")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Ver en Datos del sistema") { verEnSistema() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.top, 2)
        }
        .padding(10)
        .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Escudos preventivos, meta de espacio libre (160 / 180 / 190 GB) y mantenimiento automático al cerrar apps.
private struct TarjetaEscudos160GB: View {
    let libre: Int64
    @ObservedObject private var guardian = GuardianDisco.compartido
    @EstadoVista private var braveInstalado = false
    @EstadoVista private var braveActivo = false
    @EstadoVista private var gradleInstalado = false
    @EstadoVista private var gradleActivo = false

    var body: some View {
        let metaBytes = max(Int64(1), guardian.metaBytes)
        let progreso = min(1.0, max(0.0, Double(libre) / Double(metaBytes)))
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Label("Mantener el espacio libre automáticamente", systemImage: "shield.checkered")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.green)
                Spacer()
                HStack(spacing: 4) {
                    Text("Meta:")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(GuardianDisco.metasSugeridasGB, id: \.self) { gb in
                        let activa = guardian.metaGB == gb
                        Button {
                            guardian.establecerMeta(gb)
                        } label: {
                            Text("\(gb) GB")
                                .font(.caption2.weight(activa ? .semibold : .regular).monospacedDigit())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    activa ? Color.green : Color.primary.opacity(0.08),
                                    in: Capsule()
                                )
                                .foregroundStyle(activa ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .help("Fijar la meta de espacio libre en \(gb) GB")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                ProgressView(value: progreso, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(libre >= metaBytes ? .green : .orange)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Libre ahora: \(Formato.bytes(libre)) / Meta: \(guardian.metaGB) GB")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if libre < metaBytes {
                        Text("Antes de limpiar faltan \(Formato.bytes(metaBytes - libre))")
                            .font(.caption2.weight(.medium).monospacedDigit())
                            .foregroundStyle(.orange)
                    } else {
                        Label("Meta alcanzada", systemImage: "checkmark.circle.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.green)
                    }
                }
            }
            Text("Controles 100 % reversibles para evitar que las cachés vuelvan a comerse el espacio recuperado.")
                .font(.caption).foregroundStyle(.secondary)
            if braveInstalado {
                FilaEscudo(
                    titulo: "Escudo caché de Brave (máx. 256 MB)",
                    detalle: "Política oficial Chromium DiskCacheSize: evita que Brave vuelva a crecer a 1,6+ GB.",
                    aviso: braveActivo ? nil : "Recomendado: Brave regenera ~2 GB/día sin este tope",
                    activo: Binding(
                        get: { braveActivo },
                        set: { nuevo in
                            if EscudosPreventivos.activarEscudoBrave(nuevo) { braveActivo = nuevo }
                        }
                    )
                )
            }
            if gradleInstalado {
                FilaEscudo(
                    titulo: "Escudo retención de Gradle 8+ (7–14 días)",
                    detalle: "Crea ~/.gradle/init.d/limpiadormac-cache.init.gradle para purgar cachés viejas automáticamente.",
                    activo: Binding(
                        get: { gradleActivo },
                        set: { nuevo in
                            if EscudosPreventivos.activarEscudoGradle(nuevo) { gradleActivo = nuevo }
                        }
                    )
                )
            }
            FilaEscudo(
                titulo: "Guardián automático al cerrar apps",
                detalle: "Al cerrar Brave, Antigravity, ChatGPT o Android Studio, limpia su caché segura si crece mucho y re-comprime en LZFSE si se actualizaron.",
                activo: $guardian.autoAlCerrarApps
            )
            if let ev = guardian.ultimoEvento {
                Label(ev, systemImage: "sparkles")
                    .font(.caption2.weight(.medium)).foregroundStyle(.green)
            }
        }
        .padding(10)
        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .task {
            guardian.refrescarDisco()
            let estado = await Task.detached(priority: .utility) {
                (EscudosPreventivos.braveInstalado,
                 EscudosPreventivos.escudoBraveActivo,
                 EscudosPreventivos.gradleInstalado,
                 EscudosPreventivos.escudoGradleActivo())
            }.value
            braveInstalado = estado.0
            braveActivo = estado.1
            gradleInstalado = estado.2
            gradleActivo = estado.3
        }
    }
}

/// Fila de control reversible sin envolver un VStack multilínea dentro de `Toggle(.switch)` (evita ciclos de
/// layout en AttributeGraph dentro de un `ScrollView` en macOS 27).
private struct FilaEscudo: View {
    let titulo: String
    let detalle: String
    var aviso: String? = nil
    @Binding var activo: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(titulo).font(.caption.weight(.medium))
                Text(detalle).font(.caption2).foregroundStyle(.secondary)
                if let aviso {
                    Label(aviso, systemImage: "exclamationmark.circle.fill")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("", isOn: $activo)
                .toggleStyle(.checkbox)
                .labelsHidden()
        }
    }
}

/// Acceso directo dentro de «Liberar al máximo» para componentes grandes de Xcode protegidos por SIP
/// (Modelo predictivo CodeLM y Documentación), reflejando tanto `liberable` como `quiza` (huérfanos sin Xcode).
private struct TarjetaComponentesXcode: View {
    let recursos: [DatosDelSistema.Recurso]
    let tieneXcodeInstalado: Bool
    let verEnSistema: () -> Void

    var body: some View {
        let total = recursos.reduce(Int64(0)) { $0 + $1.liberable + $1.quiza }
        let docRecurso = recursos.first { $0.id == .documentacionXcode }
        let predRecurso = recursos.first { $0.id == .prediccionXcode }
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(tieneXcodeInstalado ? "Componentes protegidos en Xcode" : "Restos SIP de Xcode desinstalado",
                      systemImage: "hammer.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.indigo)
                Spacer()
                Text(Formato.bytes(total))
                    .font(.callout.weight(.semibold).monospacedDigit())
            }
            if let doc = docRecurso {
                let b = doc.liberable + doc.quiza
                Text(tieneXcodeInstalado
                     ? "• Documentación (\(Formato.bytes(b))): gestionable en Xcode › Ajustes › Components."
                     : "• Documentación huérfana (\(Formato.bytes(b))): purgable sin contraseña desde «Espacio purgable de macOS (MobileAsset U4)» arriba.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let pred = predRecurso {
                let b = pred.liberable + pred.quiza
                Text(tieneXcodeInstalado
                     ? "• Modelo predictivo CodeLM (\(Formato.bytes(b))): quítalo en Xcode › ⌘, › Components y desactiva Predictive code completion en Editing."
                     : "• Modelo predictivo CodeLM (\(Formato.bytes(b))): bloqueado por SIP/UAF (política «never remove») sin Xcode. No se suma a la proyección automática.")
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.85))
            }
            HStack(spacing: 8) {
                if tieneXcodeInstalado {
                    Button {
                        VistaSistema.abrir(.app("com.apple.dt.Xcode"))
                    } label: {
                        Label("Abrir Xcode", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                    .controlSize(.small)
                }
                Button {
                    VistaSistema.abrir(.ajustes(DatosDelSistema.ajustesAlmacenamiento))
                } label: {
                    Label("Almacenamiento", systemImage: "internaldrive")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Ver en Datos del sistema") { verEnSistema() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.top, 2)
        }
        .padding(10)
        .background(Color.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Lo que «Liberar al máximo» no marca, con su total y la lista para ir a cada elemento.
private struct ListaAparte: View {
    let icono: String
    let titulo: String
    let explicacion: String
    let elementos: [Elemento]
    let razon: (Elemento) -> String
    let irA: (Elemento) -> Void
    @EstadoVista private var abierta = false

    var body: some View {
        if !elementos.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Label(titulo, systemImage: icono).font(.callout.weight(.semibold))
                    Spacer()
                    Text(Formato.bytes(Totales.sumaSinRepetir(elementos)))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                Text(explicacion).font(.caption).foregroundStyle(.secondary)
                DisclosureGroup(isExpanded: $abierta) {
                    VStack(spacing: 4) {
                        ForEach(elementos.prefix(60)) { el in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(el.nombre).font(.caption.weight(.medium)).lineLimit(1)
                                    let r = razon(el)
                                    if !r.isEmpty { Text(r).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Text(Formato.bytes(el.bytesLiberables)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                EtiquetaRiesgo(riesgo: el.riesgo)
                                Button("Ver") { irA(el) }
                                    .controlSize(.mini)
                                    .help("Ir a este elemento (cierra esta hoja)")
                            }
                        }
                        if elementos.count > 60 {
                            Text("y \(elementos.count - 60) más…").font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text(abierta ? "Ocultar la lista" : "Ver la lista (\(elementos.count))").font(.caption)
                }
            }
            .padding(10)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// Lo que se ve mientras se limpia (también al cerrar una app con «Cerrar y limpiar»), con el botón para detenerlo.
private struct ProgresoLimpieza: View {
    @EnvironmentObject var almacen: Almacen

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(almacen.saliendo ? "Me cierro al terminar…" : almacen.deteniendo ? "Deteniendo…" : "Limpiando…").font(.title2.weight(.bold))
            ProgressView(value: almacen.progresoLimpieza)
            Text(almacen.mensajeLimpieza).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack {
                Text("Si lo detienes, lo ya hecho se queda hecho y lo que esté a medias se queda como estaba.")
                    .font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Button("Detener") { almacen.detenerLimpieza() }
                    .disabled(almacen.deteniendo)
            }
        }
    }
}

/// Las apps abiertas que no dejan limpiar elementos Seguro de esos `niveles` (las que bloquean al menos 50 MB), cada una
/// con «Cerrar y limpiar», y las que ya se cerraron (con su resultado y «Volver a abrir»). No se cierra nada sin un clic.
private struct AppsQueBloquean: View {
    @EnvironmentObject var almacen: Almacen
    let niveles: Set<NivelMarcado>
    let modo: ModoLimpieza
    let maximo: Bool
    @EstadoVista private var saltadas: Set<String> = []

    var body: some View {
        let apps = almacen.appsParaCerrar(niveles: niveles)
        let filas = apps.filas.filter { !saltadas.contains($0.id) }
        if !filas.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label("Apps abiertas que no dejan limpiar", systemImage: "macwindow.badge.plus")
                    .font(.callout.weight(.semibold))
                Text("No cierro nada sin que pulses su botón. La cierro como con ⌘Q (puede guardar o preguntarte; si no se cierra, no toco nada), espero a que termine, limpio solo lo suyo y luego puedes volver a abrirla.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(filas) { b in
                    FilaCerrarApp(bloqueo: b, niveles: niveles, modo: modo, maximo: maximo) { saltadas.insert(b.id) }
                }
                if apps.resto > 0 {
                    Text("\(apps.resto == 1 ? "Otra app abierta bloquea" : "Otras \(apps.resto) apps abiertas bloquean") \(Formato.bytes(apps.bytesResto)) en total: no compensa cerrarlas.")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

/// Una app abierta que bloquea elementos Seguro: «<App> está abierta y bloquea 2,1 GB [Cerrar <App> y limpiar] [Saltar]».
private struct FilaCerrarApp: View {
    @EnvironmentObject var almacen: Almacen
    let bloqueo: BloqueoDeApp
    let niveles: Set<NivelMarcado>
    let modo: ModoLimpieza
    let maximo: Bool
    let saltar: () -> Void

    var body: some View {
        let ids = Set(bloqueo.elementos)
        let lista = almacen.elementos.filter { ids.contains($0.id) && niveles.contains($0.nivel) }
        let cierre = almacen.cierres[bloqueo.bundleID]
        HStack(alignment: .center, spacing: 10) {
            Group {
                if let url = bloqueo.url {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "macwindow").font(.title2)
                }
            }
            .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(titulo(cierre, lista)).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                Text(detalle(cierre, lista)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                // Lo que se cierra además (las sesiones de Claude Code que lanzó Claude), antes de pulsar.
                if cierre == nil || cierre?.estado == .noSeCerro, let aviso = bloqueo.aviso {
                    Label(aviso, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            botones(cierre, lista)
        }
        .padding(8)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func titulo(_ cierre: CierreDeApp?, _ lista: [Elemento]) -> String {
        switch cierre?.estado {
        case .none: return "\(bloqueo.nombre) está abierta y bloquea \(Formato.bytes(Totales.sumaSinRepetir(lista)))"
        case .cerrando: return "Cerrando \(bloqueo.nombre)…"
        case .noSeCerro: return "\(bloqueo.nombre) no se cerró"
        case .limpiada, .reabierta:
            guard let r = cierre?.resultado else { return "Cerré \(bloqueo.nombre)" }
            return r.modo == .papelera
                ? "Cerré \(bloqueo.nombre) y moví \(Formato.bytes(r.enPapelera)) a la Papelera"
                : "Cerré \(bloqueo.nombre) y liberé \(Formato.bytes(r.liberadoMedido))"
        }
    }

    private func detalle(_ cierre: CierreDeApp?, _ lista: [Elemento]) -> String {
        switch cierre?.estado {
        case .none:
            return "\(Formato.listaCorta(lista.map(\.nombre))). Solo cachés y temporales que la app vuelve a crear; sus datos, sesiones y ajustes no se tocan."
        case .cerrando:
            return "Espero hasta 20 s a que se cierre. Si te pregunta algo (guardar un documento), contéstale."
        case .noSeCerro:
            return "Puede que te esté preguntando si guardas algo o que no quisiera cerrarse. No toqué nada. Nunca la cierro a la fuerza: vuelve a intentarlo cuando quieras."
        case .limpiada:
            guard let r = cierre?.resultado else { return "" }
            let quedan = r.omitidos.count + r.errores.count
            return quedan > 0 ? "\(quedan == 1 ? "Una cosa se quedó" : "\(quedan) cosas se quedaron") sin limpiar: algún ayudante suyo seguía usándolas o no se pudieron borrar."
                              : "Lo suyo ya está limpio; la app lo vuelve a crear a medida que la uses."
        case .reabierta:
            return "Se está abriendo de nuevo."
        }
    }

    @ViewBuilder
    private func botones(_ cierre: CierreDeApp?, _ lista: [Elemento]) -> some View {
        switch cierre?.estado {
        case .none, .noSeCerro:
            VStack(alignment: .trailing, spacing: 4) {
                Button(cierre == nil ? "Cerrar \(bloqueo.nombre) y limpiar" : "Intentar otra vez") {
                    almacen.cerrarYLimpiar(bloqueo, niveles: niveles, modo: modo, maximo: maximo)
                }
                .disabled(almacen.limpiando || lista.isEmpty)
                .help("Cierra \(bloqueo.nombre) como con ⌘Q y limpia solo lo suyo")
                Button("Saltar", action: saltar)
                    .buttonStyle(.link)
                    .font(.caption)
            }
            .controlSize(.small)
        case .cerrando:
            ProgressView().controlSize(.small)
        case .limpiada:
            Button("Volver a abrir \(bloqueo.nombre)") { almacen.volverAAbrir(bloqueo.bundleID) }
                .controlSize(.small)
                .disabled(bloqueo.url == nil)
        case .reabierta:
            EmptyView()
        }
    }
}

private struct GrupoRiesgo: View {
    let riesgo: Riesgo
    let elementos: [Elemento]
    let resumido: Bool

    var body: some View {
        if !elementos.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    EtiquetaRiesgo(riesgo: riesgo)
                    Text("\(elementos.count) \(elementos.count == 1 ? "elemento" : "elementos")")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Text(Formato.bytes(Totales.sumaSinRepetir(elementos)))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if resumido {
                    Text(Formato.listaCorta(elementos.sorted { $0.bytesLiberables > $1.bytesLiberables }.map(\.nombre), maximo: 4))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else {
                    ForEach(elementos.sorted { $0.bytesLiberables > $1.bytesLiberables }) { el in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(el.nombre).font(.caption.weight(.medium)).lineLimit(1)
                                if let m = el.avisos.first ?? el.motivos.first {
                                    Label(m.texto, systemImage: m.icono)
                                        .font(.caption2)
                                        .foregroundStyle(ColorMotivo.de(m.nivel))
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(Formato.bytes(el.bytesLiberables))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .help(el.comparteEspacio ? "Ocupa \(Formato.bytes(el.tamano)) contando cada copia, pero parte son clones de APFS: libera \(Formato.bytes(el.bytesLiberables))." : "Lo que se libera al borrarlo")
                        }
                    }
                }
            }
            .padding(10)
            .background(EtiquetaRiesgo.color(riesgo).opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct HojaResultado: View {
    @EnvironmentObject var almacen: Almacen
    @Environment(\.dismiss) private var cerrar
    let resultado: ResultadoLimpieza

    /// Lo que fue a la Papelera aunque se pidió eliminarlo: lo de Revisar o Cuidado, y las apps (nunca se eliminan para
    /// siempre).
    private var alaPapelera: String {
        let (n, apps) = (resultado.forzadosAPapelera, resultado.appsAPapelera)
        let cuanto = Formato.bytes(resultado.enPapelera)
        if apps == 0 {
            return "Por seguridad, \(n) \(n == 1 ? "elemento marcado" : "elementos marcados") como Revisar o Cuidado se \(n == 1 ? "movió" : "movieron") a la Papelera en vez de eliminarse (\(cuanto)): se liberan cuando la vacíes."
        }
        let deApps = apps == 1 ? "1 app" : "\(apps) apps"
        if n == 0 {
            return "Las apps nunca las elimino para siempre: \(apps == 1 ? "la app que marcaste se movió" : "las \(apps) apps que marcaste se movieron") a la Papelera (\(cuanto)) y se liberan cuando la vacíes."
        }
        return "Por seguridad, \(n) \(n == 1 ? "elemento" : "elementos") de Revisar o Cuidado y \(deApps) (nunca las elimino para siempre) se movieron a la Papelera en vez de eliminarse (\(cuanto)): se liberan cuando la vacíes."
    }

    var body: some View {
        // Nada se pudo limpiar y algo lo impidió (macOS no dejó borrar, todo estaba en uso…).
        let nada = resultado.elementosLimpiados == 0 && (!resultado.errores.isEmpty || !resultado.omitidos.isEmpty)
        // Se quedó algo sin limpiar: un error, algo que no toqué o archivos que dejé de algo que sí limpié.
        let todoLimpio = resultado.errores.isEmpty && resultado.omitidos.isEmpty && resultado.parciales.isEmpty
        VStack(spacing: 14) {
            Image(systemName: todoLimpio ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(todoLimpio ? .green : .orange)
            if nada {
                Text("No pude liberar nada").font(.title2.weight(.bold))
            } else if resultado.modo == .papelera {
                Text("\(Formato.bytes(resultado.enPapelera)) movidos a la Papelera").font(.title2.weight(.bold))
                Text("Siguen ocupando espacio hasta que vacíes la Papelera. Mientras tanto, puedes deshacerlo.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                if resultado.liberadoCalculado > 0 {
                    Text("Lo que no pasa por la Papelera ya se liberó: \(Formato.bytes(resultado.liberadoMedido)), medido en el disco.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            } else {
                Text("¡Listo! Liberaste \(Formato.bytes(resultado.liberadoMedido))")
                    .font(.title2.weight(.bold))
                Text("Liberado de verdad: lo medí en el disco antes y después de limpiar.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if resultado.maximo { cifrasDelMaximo }
                if resultado.forzadosAPapelera > 0 || resultado.appsAPapelera > 0 {
                    Text(alaPapelera).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            if resultado.comprimido > 0 {
                let comprimiendo = resultado.comprimido - resultado.unido
                Text(resultado.unido == 0
                     ? "De eso, \(Formato.bytes(resultado.comprimido)) los ahorré comprimiendo archivos, sin borrar nada: se leen igual."
                     : comprimiendo == 0
                     ? "De eso, \(Formato.bytes(resultado.unido)) los ahorré uniendo copias idénticas, sin borrar ninguna: siguen todas en su sitio."
                     : "De eso, \(Formato.bytes(resultado.comprimido)) los ahorré sin borrar nada: \(Formato.bytes(comprimiendo)) comprimiendo archivos y \(Formato.bytes(resultado.unido)) uniendo copias idénticas.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if resultado.quitadoDeICloud > 0 {
                Text("De eso, \(Formato.bytes(resultado.quitadoDeICloud)) los liberé quitando copias locales de iCloud: siguen en la nube y se descargan al abrirlos.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if !resultado.appsComprimidas.isEmpty {
                let nombres = resultado.appsComprimidas.map { (Rutas.nombre($0) as NSString).deletingPathExtension }
                Label("Comprimí \(Formato.lista(nombres)) y \(nombres.count == 1 ? "su firma sigue" : "sus firmas siguen") siendo \(nombres.count == 1 ? "válida" : "válidas"). Si alguna no se abre bien, descomprímela en Análisis › Descomprimir una app.",
                      systemImage: "app.badge.checkmark")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if resultado.sinPermisoApps {
                HStack {
                    Label("macOS no me dejó modificar apps: activa LimpiadorMac en Ajustes › Privacidad y seguridad › Gestión de apps y vuelve a limpiar.",
                          systemImage: "lock.app.dashed")
                        .font(.caption).foregroundStyle(.orange)
                    Button("Abrir Ajustes") { almacen.abrirGestionDeApps() }
                        .controlSize(.small)
                }
            }
            if resultado.detenido {
                Label("Lo detuviste: \(resultado.sinTerminar.isEmpty ? "terminé lo que tenía entre manos" : "no terminé \(Formato.listaCorta(resultado.sinTerminar))"). Lo ya hecho se queda hecho; vuelve a analizar para seguir.",
                      systemImage: "stop.circle")
                    .font(.caption).foregroundStyle(.orange).multilineTextAlignment(.center)
            }
            if resultado.difiere {
                Text("Calculado: \(Formato.bytes(resultado.liberadoCalculado)). La diferencia es lo que otros programas escribieron mientras tanto o lo que retienen clones e instantáneas.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if resultado.instantaneas > 0 {
                Label("Hay \(resultado.instantaneas == 1 ? "1 instantánea local" : "\(resultado.instantaneas) instantáneas locales") de Time Machine: lo que borraste seguirá ocupando hasta que caduquen.",
                      systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !resultado.volveraACrecer.isEmpty {
                Label("Volverá a crecer con el uso: \(Formato.lista(resultado.volveraACrecer)).", systemImage: "arrow.up.forward.circle")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Text("Ahora tienes \(Formato.bytes(almacen.disco.libre)) libres")
                .font(.headline)
                .foregroundStyle(.green)

            if !resultado.omitidos.isEmpty {
                ListaMensajes(titulo: "No toqué \(resultado.omitidos.count == 1 ? "1 elemento" : "\(resultado.omitidos.count) elementos"); te digo por qué:",
                              mensajes: resultado.omitidos, color: .orange)
            }
            // Lo que se limpió en parte (cuenta como limpiado): no va con lo que no toqué.
            if !resultado.parciales.isEmpty {
                ListaMensajes(titulo: "Dejé algunos archivos de \(resultado.parciales.count == 1 ? "1 elemento" : "\(resultado.parciales.count) elementos") que sí limpié; te digo por qué:",
                              mensajes: resultado.parciales, color: .orange)
            }
            if !resultado.errores.isEmpty {
                ListaMensajes(titulo: "No se pudo borrar todo (\(resultado.errores.count)):", mensajes: resultado.errores, color: .secondary)
            }

            HStack {
                if resultado.restaurables > 0, almacen.ultimaLimpieza != nil {
                    Button {
                        almacen.deshacer()
                        cerrar()
                    } label: {
                        Label("Deshacer", systemImage: "arrow.uturn.backward")
                    }
                    .help("Devuelve todo a su sitio original")
                }
                Spacer()
                // Solo lo que movió esta limpieza y sigue en la Papelera (lo demás que haya en ella no se toca).
                if let esta = resultado.papelera {
                    let quedan = esta.movimientos.filter { Rutas.existe($0.enPapelera) }
                    if !quedan.isEmpty { BotonVaciarEsta(limpieza: LimpiezaGuardada(fecha: esta.fecha, movimientos: quedan)) }
                }
                Button("Cerrar") { cerrar() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
    }

    /// «Liberar al máximo»: lo medido, lo comprimido, lo que quedó en la Papelera y lo purgable, por separado.
    private var cifrasDelMaximo: some View {
        HStack(alignment: .top, spacing: 18) {
            Cifra(titulo: "Liberado (medido)", valor: resultado.liberadoMedido)
            if resultado.comprimido > 0 { Cifra(titulo: "Comprimido sin borrar", valor: resultado.comprimido) }
            if resultado.enPapelera > 0 { Cifra(titulo: "En la Papelera", valor: resultado.enPapelera) }
            if resultado.purgable >= 100_000_000 {
                Cifra(titulo: "Purgable", valor: resultado.purgable)
                    .help("Espacio que macOS libera solo cuando le hace falta: no lo cuento como liberado.")
            }
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct Cifra: View {
    let titulo: String
    let valor: Int64

    var body: some View {
        VStack(spacing: 2) {
            Text(Formato.bytes(valor)).font(.callout.weight(.semibold).monospacedDigit())
            Text(titulo).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// «Vaciar solo lo de esta limpieza»: borra de la Papelera lo que movió esa limpieza, y nada más, tras confirmarlo.
struct BotonVaciarEsta: View {
    @EnvironmentObject var almacen: Almacen
    let limpieza: LimpiezaGuardada
    @EstadoVista private var confirmar = false

    var body: some View {
        let n = limpieza.movimientos.count
        Button("Vaciar solo lo de esta limpieza (\(Formato.bytes(limpieza.bytes)))") { confirmar = true }
            .disabled(almacen.limpiando)
            .help("Borra de la Papelera solo lo que movió esta limpieza; lo demás que tengas en ella no se toca")
            .confirmationDialog("¿Borrar para siempre lo que movió esta limpieza?", isPresented: $confirmar) {
                Button("Borrar \(n == 1 ? "1 cosa" : "\(n) cosas") (\(Formato.bytes(limpieza.bytes)))", role: .destructive) {
                    almacen.vaciarSoloEsta(limpieza)
                }
            } message: {
                Text("Se borran de la Papelera solo \(n == 1 ? "la cosa que movió" : "las \(n) cosas que movió") esta limpieza. Lo demás que tengas en la Papelera no se toca. Ya no podrás deshacer esta limpieza.")
            }
    }
}

private struct ListaMensajes: View {
    let titulo: String
    let mensajes: [String]
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(titulo).font(.callout.weight(.semibold)).foregroundStyle(color)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(mensajes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 110)
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
    }
}
