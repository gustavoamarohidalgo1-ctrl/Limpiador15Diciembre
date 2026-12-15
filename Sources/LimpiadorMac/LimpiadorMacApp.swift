import AppKit
import SwiftUI

/// Alias directo al `@frozen @propertyWrapper SwiftUI.State<Value>` para compilar limpiamente con Command Line Tools
/// en macOS 27 (donde `SwiftUICore` declara también una macro `State()` sin incluir el plugin `SwiftUIMacros` en CLT).
typealias EstadoVista<Value> = SwiftUI.State<Value>

@main
struct LimpiadorMacApp: App {
    @StateObject private var almacen = Almacen()
    @NSApplicationDelegateAdaptor(DelegadoDeLaApp.self) private var delegado

    init() {
        // Modos CLI auditados como administrador (invocados por osascript sin parámetros de ruta externos).
        let subcomando = CommandLine.arguments.dropFirst().first
        if subcomando == "--optimizar-apps-root" {
            exit(OptimizadorAppsRoot.ejecutarComoRoot())
        }
        if subcomando == "--limpiar-servicios-huerfanos" {
            exit(OptimizadorAppsRoot.limpiarServiciosHuerfanosComoRoot())
        }
        if subcomando == "--maximo-root" {
            exit(OptimizadorAppsRoot.ejecutarMaximoRoot(argumentos: CommandLine.arguments))
        }
        // Modo diagnóstico: `LimpiadorMac --diagnostico` imprime el análisis en la terminal sin abrir ventanas. Con
        // `--maximo`, también lo que haría «Liberar al máximo», por bloques (sin ejecutar nada).
        if CommandLine.arguments.contains("--diagnostico") {
            Diagnostico.ejecutar(detallado: CommandLine.arguments.contains("--motivos"),
                                 rutas: CommandLine.arguments.contains("--rutas"),
                                 maximo: CommandLine.arguments.contains("--maximo"))
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup("LimpiadorMac") {
            VistaPrincipal()
                .environmentObject(almacen)
                .frame(minWidth: 1180, minHeight: 700)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Análisis") {
                Button("Analizar a fondo") { almacen.analizar() }
                    .keyboardShortcut("r")
                    .disabled(almacen.analizando || almacen.ocupado)
                Button("Ver historial de limpiezas") { almacen.abrirHistorial() }
                // Las apps que comprimió LimpiadorMac, por si alguna no se abre bien: vuelven a guardarse como venían.
                Menu("Descomprimir una app") {
                    if almacen.appsComprimidas.isEmpty {
                        Text("No hay ninguna app comprimida")
                    }
                    ForEach(almacen.appsComprimidas) { r in
                        Button("\(r.nombre) (\(Formato.numero(r.archivos.count)) archivos, \(Formato.haceCuanto(r.fecha).lowercased()))") {
                            almacen.descomprimirApp(r)
                        }
                    }
                }
                .disabled(almacen.analizando || almacen.ocupado)
            }
        }
    }
}

/// Al salir (⌘Q, cerrar sesión o apagar) mientras se limpia, se ejecuta el orquestador de «Liberar al máximo» o hay
/// una acción de sistema activa, la app no se cierra a mitad de un archivo: pide detener y se cierra limpiamente al
/// terminar lo que tiene entre manos (y tras reabrir las apps cerradas temporalmente), sin dejar copias a medias.
@MainActor
final class DelegadoDeLaApp: NSObject, NSApplicationDelegate {
    private var esperandoSalida = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let almacen = Almacen.actual
        let orq = OrquestadorMaximo.compartido
        let sistema = EstadoSistema.compartido
        let limpiando = almacen?.limpiando ?? false
        guard limpiando || orq.enMarcha || sistema.algunaAccionActiva else { return .terminateNow }

        if orq.enMarcha {
            orq.detener()
            esperarYTerminar()
            return .terminateLater
        }
        if sistema.algunaAccionActiva {
            if limpiando { almacen?.detenerLimpieza() }
            esperarYTerminar()
            return .terminateLater
        }
        almacen?.salirAlTerminar()
        return .terminateLater
    }

    private func esperarYTerminar() {
        guard !esperandoSalida else { return }
        esperandoSalida = true
        Task { @MainActor [weak self] in
            while OrquestadorMaximo.compartido.enMarcha
                    || (Almacen.actual?.limpiando ?? false)
                    || EstadoSistema.compartido.algunaAccionActiva {
                try? await Task.sleep(for: .milliseconds(200))
            }
            self?.esperandoSalida = false
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }
}

enum Diagnostico {
    /// `detallado` (--motivos) imprime todos los motivos; `rutas` (--rutas), las rutas de los elementos que tienen varias;
    /// `maximo` (--maximo), el plan de «Liberar al máximo» por bloques.
    static func ejecutar(detallado: Bool, rutas: Bool, maximo: Bool = false) {
        let d = InfoDisco.actual()
        print("Disco: \(Formato.bytes(d.libre)) libres de verdad + \(Formato.bytes(d.purgable)) purgables (el Finder dice \(Formato.bytes(d.libreImportante))) de \(Formato.bytes(d.total)) · volumen de datos: \(Formato.bytes(d.usadoDatos)) usados")
        let instantaneas = Instantaneas.locales()
        print("Instantáneas locales: \(instantaneas.map(String.init) ?? "no se pudo saber")\(instantaneas.map { $0 > 0 ? " (de Time Machine: \(Instantaneas.deTimeMachine().map(String.init) ?? "?"))" : "" } ?? "")")
        print("Acceso total al disco: \(Seguridad.tieneAccesoTotal() ? "sí" : "no")")
        let t0 = Date()
        let p = Procesos.capturar()
        print("Procesos: \(p.programas.count) programas, \(p.apps.count) apps, \(Formato.numero(p.abiertos.cuantas)) rutas abiertas, Gradle \(p.versionesGradle.sorted().joined(separator: ", "))\(p.gradleSinVersion ? " (y uno sin versión)" : "") · fiable: \(p.fiable ? "sí" : "NO") · \(String(format: "%.2f", Date().timeIntervalSince(t0))) s")
        final class Suma: @unchecked Sendable {
            var todos: [Elemento] = []
            var porRiesgo: [Riesgo: Int] = [:]
            var ultimaFase = -1
        }
        let suma = Suma()
        let inicio = Date()
        let indice = Escaner().ejecutar(
            progreso: { e in
                if e.fase != suma.ultimaFase {
                    suma.ultimaFase = e.fase
                    print("\n▶︎ \(e.mensaje)  \(e.detalle)")
                }
            },
            entrega: { els in
                suma.todos += els
                for e in els {
                    suma.porRiesgo[e.riesgo, default: 0] += 1
                    let marca = e.seleccionado ? "[x]" : "[ ]"
                    let abierta = e.abiertoAhora ? " ⚡︎" + (e.usadoPor.map { " (\($0))" } ?? "") : ""
                    let maximo = e.nivel == .maximo ? " · Modo máximo" : ""
                    print("  \(marca) \(Formato.bytes(e.tamano).padding(toLength: 10, withPad: " ", startingAt: 0)) \(e.riesgo.etiqueta.padding(toLength: 8, withPad: " ", startingAt: 0)) \(Formato.haceCuanto(e.ultimoUso).padding(toLength: 14, withPad: " ", startingAt: 0)) \(e.nombre)\(abierta)\(maximo)  —  \(e.rutas.count > 1 ? "\(e.rutas.count) rutas" : Formato.rutaCorta(e.rutaPrincipal))")
                    // Lo que libera de verdad, si comparte espacio con clones.
                    if e.comparteEspacio {
                        let dentro = max(0, e.tamano - e.bytesLiberables - e.retenido)
                        print("         = libera \(Formato.bytes(e.bytesLiberables)) (ocupa \(Formato.bytes(e.tamano)): \(Formato.bytes(e.retenido)) compartidos con clones que se quedan, \(Formato.bytes(dentro)) de copias de dentro que el disco guarda una vez)")
                    }
                    // Lo que se comprime o se une: cuántos archivos, cuánto ocupan y el ahorro estimado.
                    if let p = e.prevision, e.accion.une {
                        print("         = une \(Formato.numero(p.archivos.count)) \(p.archivos.count == 1 ? "copia que ocupa" : "copias que ocupan") \(Formato.bytes(p.ocupan)) con \(Formato.rutaCorta(p.requiere ?? "?")): ahorro \(Formato.bytes(p.ahorro))")
                    } else if let p = e.prevision {
                        print("         = comprime \(Formato.numero(p.archivos.count)) archivos que ocupan \(Formato.bytes(p.ocupan)): ahorro estimado \(Formato.bytes(p.ahorro))")
                    }
                    // El comando oficial que se ejecutaría (no se ejecuta en el diagnóstico).
                    if let linea = e.accion.lineaDeComando {
                        print("         = ejecutaría «\(linea)»")
                    }
                    if rutas && e.rutas.count > 1 {
                        for (i, u) in e.rutas.enumerated() {
                            let ocupa = i < e.tamanosRutas.count ? e.tamanosRutas[i] : 0
                            print("         → \(Formato.bytes(ocupa).padding(toLength: 10, withPad: " ", startingAt: 0)) \(Formato.rutaCorta(u))")
                        }
                    }
                    let mostrar = detallado ? e.motivos : e.motivos.filter { $0.nivel >= .aviso }
                    for m in mostrar {
                        let icono = ["✓", "·", "!", "✗"][m.nivel.rawValue]
                        print("         \(icono) \(m.etiqueta): \(m.texto)")
                    }
                }
            })
        print("\nÍndice: \(Formato.numero(indice.archivosTotales)) archivos, \(Formato.bytes(indice.bytesTotales)), \(indice.carpetas.count) carpetas registradas, \(String(format: "%.1f", indice.duracion)) s (sin permiso: \(indice.sinPermiso))")
        let compartido = indice.raices.reduce(Int64(0)) { $0 + (indice.info($1)?.compartido ?? 0) }
        print("Clones: \(Formato.bytes(compartido)) retenidos o pendientes de comprobación · \(indice.cantidadClonados) archivos con copias exactas")
        let duracion = Date().timeIntervalSince(inicio)
        // Lo que hace la app justo al terminar el análisis (`Almacen.aplicarRecomendaciones`): vuelve a
        // mirar qué está en uso y marca lo recomendado que ya está libre (o que lleva 30 min quieto). Una sola captura para
        // eso, el reparto y --maximo, para que no discrepen entre sí.
        let alTerminar = Procesos.capturar()
        let dias = Almacen.diasSinUsoGuardados
        let finales = Elemento.alTerminarAnalisis(suma.todos, alTerminar) { $0.categoria != .apps || ($0.diasSinUso ?? 0) >= dias }
        // Lo que se midió (índice y fuera de tu carpeta) y la Papelera, para «Datos del sistema».
        var visto: Int64?
        var papeleraMedida: Int64 = 0
        if Rutas.casaDePrueba {
            print("Sin revisar: no aplica (casa de prueba)")
        } else {
            let papelera = Limpiador.tamanoPapelera()
            let t = Date()
            let fuera = MedidaFuera.medir()
            let usado = InfoDisco.actual().usadoDatos
            let sin = fuera.flatMap { indice.sinRevisar(usadoDatos: usado, papelera: papelera, fuera: $0) }
            visto = fuera.map { indice.bytesTotales + indice.medidoFuera($0) }
            papeleraMedida = papelera
            print("Revisado: índice \(Formato.bytes(indice.bytesTotales)) + fuera de tu carpeta \(fuera.map { Formato.bytes(indice.medidoFuera($0)) } ?? "?") + Papelera \(Formato.bytes(papelera)) · sin revisar: \(sin.map(Formato.bytes) ?? "?") de \(Formato.bytes(usado)) (du tardó \(String(format: "%.1f", Date().timeIntervalSince(t))) s, después del análisis)")
        }
        print("Sensibles: \(indice.sensibles.count) · Repos: \(indice.repos.count) · Releases: \(indice.releases.count) · Artefactos: \(indice.artefactos.count) · Duplicables: \(indice.duplicables.count)")
        if !indice.probablesRestos.isEmpty {
            print("Probables restos sin medir (sin Acceso total): " + indice.probablesRestos.map { "\($0.nombre) (\($0.carpetas.count): \($0.carpetas.joined(separator: ", ")))" }.joined(separator: " · "))
        }
        if !indice.otrasNubes.isEmpty { print("Otras nubes (solo se informa): \(indice.otrasNubes.joined(separator: ", "))") }
        if !indice.raicesConRestos.isEmpty {
            print("Restos de una compresión que se cortó (no se ofrecen; la próxima limpieza los recoge): " + indice.raicesConRestos.map { Formato.rutaCorta($0) }.joined(separator: ", "))
        }
        for nota in indice.notas {
            print("Nota (\(nota.categoria.titulo), no se ofrece borrar): \(nota.titulo) — \(Formato.bytes(nota.bytes)) — \(Formato.rutaCorta(nota.ruta))")
            if detallado { print("         · \(nota.texto)") }
        }
        let comprimidas = AppsComprimidas.lista(olvidar: false)
        if !comprimidas.isEmpty {
            print("Apps comprimidas (se pueden descomprimir): " + comprimidas.map { "\($0.nombre) (\($0.archivos.count) archivos)" }.joined(separator: " · "))
        }
        // Las líneas de arriba son el estado del análisis; esto es lo que la app marca además al terminar.
        let nuevos = zip(suma.todos, finales).filter { !$0.0.seleccionado && $0.1.seleccionado }
        if !alTerminar.fiable {
            print("Al terminar el análisis no pude ver qué está en uso: no marco nada más (como la app)")
        } else if nuevos.isEmpty {
            print("Al terminar el análisis vuelvo a mirar qué está en uso: no marco nada más")
        } else {
            print("Al terminar el análisis vuelvo a mirar qué está en uso y marco además \(nuevos.count) \(nuevos.count == 1 ? "elemento" : "elementos") (\(Formato.bytes(Totales.sumaSinRepetir(nuevos.map(\.1))))):")
            for (antes, el) in nuevos {
                let reciente = antes.esperaQuieto && !el.esperaQuieto ? "  (ya sin «Cambió hace poco»)" : ""
                let libre = antes.abiertoAhora && !el.abiertoAhora ? "  (ya no lo usa \(antes.usadoPor ?? "nadie"))" : ""
                print("  [x] \(Formato.bytes(el.tamano).padding(toLength: 10, withPad: " ", startingAt: 0)) \(el.riesgo.etiqueta.padding(toLength: 8, withPad: " ", startingAt: 0)) \(el.nombre)\(reciente)\(libre)  —  \(el.rutas.count > 1 ? "\(el.rutas.count) rutas" : Formato.rutaCorta(el.rutaPrincipal))")
            }
        }
        print("Total encontrado: \(Formato.bytes(Totales.sumaSinRepetir(suma.todos))) libera (ocupa \(Formato.bytes(Totales.sumaSinRepetir(suma.todos, liberable: false)))) · Preseleccionado: \(Formato.bytes(Totales.sumaSinRepetir(suma.todos.filter(\.seleccionado)))) al analizar · \(Formato.bytes(Totales.sumaSinRepetir(finales.filter(\.seleccionado)))) al terminar")
        print(RepartoEncontrado.lineaDeDiagnostico(finales, alTerminar, indice: indice))
        let porCategoria = Dictionary(grouping: suma.todos, by: \.categoria)
        for c in Categoria.allCases {
            let lista = porCategoria[c] ?? []
            print("  \(c.titulo.padding(toLength: 26, withPad: " ", startingAt: 0)) \(String(lista.count).padding(toLength: 5, withPad: " ", startingAt: 0)) \(Formato.bytes(Totales.sumaSinRepetir(lista)))")
        }
        print("Por riesgo: seguro \(suma.porRiesgo[.seguro] ?? 0), revisar \(suma.porRiesgo[.revisar] ?? 0), cuidado \(suma.porRiesgo[.cuidado] ?? 0)")
        print("Tiempo total: \(String(format: "%.1f", duracion)) s")
        let appsExtra = indice.apps.filter { !$0.hasPrefix("/Users/Shared/") }
        let informeSistema = DatosDelSistema.imprimir(visto: visto, papelera: papeleraMedida, appsExtra: appsExtra)
        if maximo {
            imprimirMaximo(finales, alTerminar, indice: indice, sistema: informeSistema,
                           disco: InfoDisco.actual())
        }
    }

    /// Lo que haría «Liberar al máximo», por bloques, como lo calcula la hoja: con lo que está en uso al terminar el
    /// análisis (`todos` ya lo lleva mirado con la captura `p`). No se marca, cierra ni borra nada.
    private static func imprimirMaximo(_ todos: [Elemento], _ p: Procesos, indice: Indice, sistema: DatosDelSistema.Informe?,
                                        disco: InfoDisco) {
        let libreActual = disco.libre
        let bloqueos = CierreDeApps.bloqueosAhora(todos, p)
        let bloqueoGradle = CierreDeGradle.bloqueo(todos, p)
        let propuesta = CierresDeSesion.detectar(todos, p)
        var plan = PlanMaximo.calcular(todos, bloqueos: bloqueos)
        let lote = LoteMaximo(plan: plan, visibles: todos, indice: indice, bloqueos: bloqueos,
                              bloqueoGradle: bloqueoGradle, propuesta: propuesta, conservarInstalaciones: false,
                              deficit: max(0, LoteMaximo.objetivo - disco.libre))
        let previstos = Set(lote.inmediatos.map(\.id))
        plan.fuera.removeAll { previstos.contains($0.id) }
        let aceptados = Set(lote.usuario.map(\.id))
        func linea(_ el: Elemento, _ marca: String, nota: String = "") {
            let maximo = el.nivel == .maximo ? " · Modo máximo" : ""
            print("    \(marca) \(Formato.bytes(el.bytesLiberables).padding(toLength: 10, withPad: " ", startingAt: 0)) \(el.riesgo.etiqueta.padding(toLength: 8, withPad: " ", startingAt: 0)) \(el.nombre)\(maximo)\(nota)")
        }
        func bloque(_ titulo: String, _ lista: [Elemento], marca: String, notas: (Elemento) -> String = { _ in "" }) {
            print("\n  \(titulo) — \(Formato.bytes(Totales.sumaSinRepetir(lista))) (\(lista.count) \(lista.count == 1 ? "elemento" : "elementos"))")
            for el in lista { linea(el, marca, nota: notas(el)) }
            for c in PlanMaximo.costes(lista) where marca == "[x]" { print("    Coste: \(c)") }
        }
        print("\n▶︎ Liberar al máximo (lo que haría; no se ejecuta nada)\(p.fiable ? "" : " · NO se pudo ver qué está en uso: no se marcaría nada")")
        bloque("Se regenera solo o ya no se usa", plan.regenera.filter { aceptados.contains($0.id) }, marca: "[x]")
        bloque("Sin borrar nada: comprimir (LZFSE), unir copias y compactar", plan.sinBorrar.filter { aceptados.contains($0.id) }, marca: "[x]")
        bloque("Se vuelve a descargar o a recompilar", plan.cuesta.filter { aceptados.contains($0.id) }, marca: "[x]")
        let porID = Dictionary(uniqueKeysWithValues: todos.map { ($0.id, $0) })
        let deApps = lote.apps.map { b in (b, b.elementos.compactMap { porID[$0] }) }
        print("\n  Cierres opcionales incluidos en el mismo lote de Máximo — \(Formato.bytes(Totales.sumaSinRepetir(deApps.flatMap(\.1))))")
        for (b, lista) in deApps {
            print("    \(b.nombre) (\(b.bundleID)): \(Formato.bytes(Totales.sumaSinRepetir(lista))) — \(Formato.listaCorta(lista.map(\.nombre), maximo: 4))")
            if let aviso = b.aviso { print("      ! \(aviso)") }
        }
        if !lote.sesion.vacios {
            print("  Requieren confirmación de esta sesión · \(lote.sesion.descripcion)")
        }
        for proyecto in lote.sesion.proyectos {
            for el in proyecto.elementos.compactMap({ porID[$0] }) { linea(el, "[P]") }
        }
        if let bg = lote.gradle {
            let listaG = bg.elementos.compactMap { porID[$0] }
            print("\n  Deteniendo Gradle ocioso (1 clic, SIGTERM suave) — \(Formato.bytes(bg.bytes)) (\(bg.pids.count) daemons\(bg.compilando ? ", COMPILANDO" : ""))")
            for el in listaG { linea(el, "[G]") }
        }
        if let opt = sistema?.optAppsRoot {
            let parteCLT = opt.ahorroCLT > 0 ? " + \(Formato.bytes(opt.ahorroCLT)) CLT (\(Formato.numero(opt.archivosCLT)))" : ""
            print("\n  Optimizando apps de root sin borrar (1 clic con contraseña) — \(Formato.bytes(opt.ahorroTotal)) (\(Formato.bytes(opt.ahorroClonacion)) clones CoW + \(Formato.bytes(opt.ahorroCompresion)) LZFSE\(parteCLT)) — \(opt.apps.map(\.nombre).joined(separator: ", "))")
        }
        if let term = sistema?.limpiezaTerminal {
            print("\n  Limpieza de sistema con contraseña — \(Formato.bytes(term.bytes)): \(term.partes.joined(separator: ", "))")
        }
        if let servs = sistema?.serviciosHuerfanos, !servs.isEmpty {
            print("  Servicios huérfanos en /Library: \(servs.count) (\(Formato.bytes(servs.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) })))")
        }
        if let pd = sistema?.purgableDetalle {
            let docsU4 = (sistema?.tieneXcodeInstalado == false) ? pd.mobileAssetUrgencia4 : 0
            print("\n  Espacio purgable CacheDelete (sin contraseña) — U3: \(Formato.bytes(pd.urgencia3Total)) (fspurgeable \(Formato.bytes(pd.fspurgeable)), contenedores \(Formato.bytes(pd.appContainers)), Spotlight \(Formato.bytes(pd.spotlightUrgencia3))) · U4: \(Formato.bytes(pd.urgencia4Total)) (Spotlight \(Formato.bytes(pd.spotlightUrgencia4)), MobileAsset \(Formato.bytes(pd.mobileAssetUrgencia4))\(docsU4 > 0 ? " [docs Xcode huérfanas]" : ""))")
        }
        if let sleep = sistema?.sleepimage, sleep > 0 {
            print("  Imagen de hibernación (sleepimage, opcional reversible): \(Formato.bytes(sleep))")
        }
        if !plan.optInHuerfanos.isEmpty {
            bloque("Opt-In: herramientas huérfanas, restos de apps borradas y zips extraídos (Papelera)", plan.optInHuerfanos, marca: "[+]")
        }
        if !plan.agresivos.isEmpty {
            bloque("Apps y entornos (Papelera, requiere confirmación)", plan.agresivos, marca: "[!]")
        }
        if let sistema {
            for r in sistema.componentesCondicionales {
                print("  Revisar en Ajustes · \(r.titulo) · hasta \(Formato.bytes(r.bytesCondicionales)), sin sumar al lote.")
            }
            for r in sistema.componentesSinRetirada {
                print("  Sin retirada local confirmada · \(r.titulo) · \(Formato.bytes(r.bytes)) instalados, 0 B previstos.")
            }
        }
        if let archivo = indice.archivoSIGA {
            print("  [ ] Archivar y verificar SIGA · \(archivo.raices.count) carpetas, \(archivo.bases) bases. Solo al elegirlo en Máximo. Ahorro pendiente de verificación.")
        }
        let resultados = plan.nunca.filter(ArchivosMaximo.opcional)
        if !resultados.isEmpty {
            bloque("Resultados de pruebas e historial para elegir por separado (Papelera)", resultados, marca: "[ ]")
        }
        bloque("No lo marco: puede ser valioso o no se puede recuperar (Revisar y Cuidado)",
               plan.nunca.filter { !ArchivosMaximo.opcional($0) }, marca: "[ ]")
        bloque("Se queda fuera por ahora (Seguro, pero en uso, reciente, con un aviso, desmarcado a mano o salidas de un proyecto activo)", plan.fuera, marca: "[ ]") { el in
            "  — \(PlanMaximo.porQueFuera(el))"
        }
        // Lo que Limpiador se saltaría ahora porque algo lo usa, con lo que diría (qué proceso y qué ruta).
        let enUso = plan.fuera.filter { p.quienUsa($0) != nil }
        if !enUso.isEmpty {
            print("\n  Si limpiaras ahora, me saltaría \(enUso.count) \(enUso.count == 1 ? "elemento" : "elementos") en uso (lo que diría):")
            for el in enUso.prefix(12) { print("    \(el.nombre): \(p.porQueSeSalta(el) ?? "?")") }
            if enUso.count > 12 { print("    y \(enUso.count - 12) más") }
        }
        print("\n  Desglose de Máximo (incluido en la estimación)")
        for fila in AreaMaximo.filas(lote: lote, visibles: todos) {
            print("    \(fila.area.rawValue) · \(fila.texto)")
        }
        let medir = CommandLine.arguments.contains("--medir-caches") && !Rutas.casaDePrueba
        let lectura = medir ? MedicionAdicional.leer() : nil
        if medir && lectura == nil { print("  No se pudo completar la medición opcional con contraseña.") }
        let local = LimpiezaLocal(disco: disco, lote: lote, visibles: todos, informe: sistema, adicional: lectura)
        if let lectura {
            for accion in sistema?.accionesRootExtras ?? [] {
                print("  \(accion.titulo) · \(Formato.bytes(lectura.bytes(accion))) adicionales confirmados.")
            }
        }
        print("\n  \(local.tituloSesion) · \(local.ahorro) bytes si se completan los cierres y las acciones que requieren permiso.")
        print("  Usuario \(Formato.bytes(local.usuario)) con cierres autorizados · Sistema \(Formato.bytes(local.sistema)) · Optimización adicional \(Formato.bytes(local.compresion))")
        print("  Las acciones de administrador requieren autorización. Las dependencias se retiran solo con confirmación.")
        print("  Incluye \(Formato.bytes(lote.bytesAPFS)) por referencias APFS conjuntas. Papelera aparte: \(Formato.bytes(lote.bytesPapelera)).")
        print("  Excluidos por protección o falta de ahorro conjunto: \(lote.reservados). Las purgas de macOS solo se miden después.")
        print("  Base actual: \(LimpiezaLocal.gb(libreActual)). Disponible previsto: \(LimpiezaLocal.gb(local.libre)). Para \(LoteMaximo.metaGB()) GB faltan \(Formato.bytes(max(0, LoteMaximo.objetivo - local.libre))).")
        if !plan.aLimpiar().allSatisfy({ $0.riesgo == .seguro }) { print("  ✗ ERROR: algo que no es Seguro entraría solo") }
    }
}
