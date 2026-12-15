import AppKit
import Foundation

/// Borra (o comprime) lo que el usuario seleccionó. Antes de tocar cada elemento vuelve a comprobar que sea seguro:
/// rutas protegidas, apps abiertas, emuladores encendidos y programas con archivos abiertos dentro.
enum Limpiador {
    /// Cada cuántos segundos se vuelve a mirar qué está funcionando mientras se limpia (git gc o una carpeta
    /// enorme pueden tardar minutos, y mientras tanto se puede abrir una app).
    private static let vigenciaProcesos: TimeInterval = 3

    /// `cancelado` se consulta antes de cada elemento y, al comprimir, antes de cada lote: si devuelve true, lo que
    /// quedaba no se toca. `capturar` y `libre` solo se cambian en las pruebas, para simular lo que está funcionando y el
    /// espacio libre que ve git antes de compactar. `continuarMaximo` se consulta solo en los límites de los elementos.
    /// Si se alcanzó la meta, se conserva el registro de lo hecho sin simular una cancelación ni interrumpir una operación.
    ///
    /// Con `maximo` («Liberar al máximo») se limpia como en el modo definitivo y en este orden: los comandos oficiales, lo
    /// Seguro de mayor a menor (sin pasar por la Papelera), lo de Revisar o Cuidado que elegiste a mano (a la Papelera; lo
    /// que no puede ir a ella no se toca), comprimir y unir copias. Antes de cada elemento se vuelve a comprobar que nada
    /// lo use y que no haya cambiado.
    ///
    /// Antes de nada se recoge lo que dejó una compresión o una unión que se cortó (`recogerRestos`), se limpie lo que se
    /// limpie; `raicesConRestos` son las carpetas en las que el análisis vio restos (`Indice.raicesConRestos`).
    static func limpiar(_ elementos: [Elemento], modo modoPedido: ModoLimpieza, maximo: Bool = false,
                        raicesConRestos: [String] = [],
                        progreso: @Sendable (Double, String) -> Void,
                        cancelado: () -> Bool = { false },
                        continuarMaximo: (Elemento) -> Bool = { _ in true },
                        capturar: () -> Procesos = { Procesos.capturar() },
                        libre: () -> Int64 = { InfoDisco.libreAhora() }) -> ResultadoLimpieza {
        let fm = FileManager.default
        let modo: ModoLimpieza = maximo ? .definitivo : modoPedido
        // Primero, lo que dejó una compresión o una unión que se cortó (se colgó la app, se cerró de golpe, se apagó el
        // Mac): solo se borra lo que está repetido, y antes de medir el disco (no es parte de esta limpieza).
        let restos = recogerRestos(elementos, ademas: raicesConRestos, progreso: progreso)
        // Lo liberado se mide en el disco (libre de verdad, sin lo purgable) y además se calcula, para explicar
        // las diferencias: otros programas escribiendo, clones que se quedan, instantáneas de Time Machine.
        let libreAntes = InfoDisco.libreAhora()
        let instantaneas = Instantaneas.locales() ?? 0
        var eliminadas: [(String, Int64)] = []   // rutas eliminadas para siempre y lo que liberan
        var liberadoAparte: Int64 = 0           // simuladores, Papelera y git: lo que liberan sin pasar por rutas
        var enPapelera: Int64 = 0
        var procesos = capturar()
        if !procesos.fiable { procesos = capturar() }   // un fallo pasajero de ps: se intenta otra vez
        var capturados = Date()
        var errores: [String] = restos.avisos
        var omitidos: [String] = []
        var parciales: [String] = []
        var movimientos: [Movimiento] = []
        var registro: [String] = []
        var limpiados = 0
        var forzados = 0
        var appsAPapelera = 0
        var bytes: Int64 = 0
        var exitosos = Set<Elemento.ID>()
        var comprimido: Int64 = 0
        var unido: Int64 = 0
        var quitadoDeICloud: Int64 = 0
        var appsComprimidas: [String] = []
        var appsFirmaValida = Set<String>()
        var sinPermisoApps = false
        var detenido = false
        var sinTerminar: [String] = []

        // Vaciar la Papelera va primero: después se llevaría por delante lo que esta misma limpieza acaba de mover allí.
        // Después, los comandos oficiales (brew cleanup…), que ya dejan su parte hecha. Comprimir y unir copias van al
        // final: lo que se borra antes ya no hace falta cambiarlo. Y unir, después de comprimir: así las copias heredan
        // la compresión del original (comprimir un clon después rompería los bloques que comparte).
        let esComando = { (el: Elemento) in el.accion.lineaDeComando != nil }
        var borrar = elementos.filter { $0.accion != .vaciarPapelera && !esComando($0) && !$0.accion.noBorraNada }
        if maximo {
            // Lo Seguro primero y de mayor a menor (lo grande libera sitio pronto, y comprimir necesita margen); lo de
            // Revisar o Cuidado, que va a la Papelera, después.
            borrar.sort { a, b in
                if (a.riesgo == .seguro) != (b.riesgo == .seguro) { return a.riesgo == .seguro }
                // La caché de Electron solo aporta bloques tras retirar las dependencias.
                let ca = CacheElectronAPFS.esCache(a), cb = CacheElectronAPFS.esCache(b)
                if ca != cb { return !ca }
                return a.bytesLiberables > b.bytesLiberables
            }
        }
        var ordenados = elementos.filter { $0.accion == .vaciarPapelera }
        ordenados += elementos.filter(esComando)
        ordenados += borrar
        // Los destinos de las uniones entre sesiones se eligen después del origen
        // en orden lexicográfico. El plan pudo reordenarlos por tamaño.
        ordenados += elementos.filter { !$0.originalesSIGA.isEmpty }
            .sorted { $0.rutaPrincipal.path > $1.rutaPrincipal.path }
        ordenados += elementos.filter { $0.accion.noBorraNada && !$0.accion.une }
        ordenados += elementos.filter { $0.accion.une && $0.originalesSIGA.isEmpty }
        // Las copias que se van a cambiar por un clon de otra no se comprimen antes: dejarían de estarlo al unirlas.
        let aUnir = Set(elementos.flatMap { el -> [String] in
            if case .clonar(let union) = el.accion { return union.todasLasCopias.map(\.ruta) + el.originalesSIGA }
            return []
        })
        // Lo que esta limpieza borra o manda a la Papelera: una copia que esté ahí no vale para borrar lo de /tmp que la
        // necesita (luego se vaciaría la Papelera y no quedaría ninguna).
        let quitadas = Set(elementos.filter { $0.accion == .borrar || $0.enPapeleraMaximo }.flatMap { $0.rutas.map(\.path) })
        for (i, el) in ordenados.enumerated() {
            progreso(Double(i) / Double(max(elementos.count, 1)), el.nombre)
            // Se pidió detener: lo ya hecho se queda hecho y lo demás no se empieza.
            if detenido || cancelado() {
                detenido = true
                sinTerminar.append(el.nombre)
                continue
            }
            if maximo && !continuarMaximo(el) { break }
            // En «Liberar al máximo» lo que no es Seguro solo entra si va a la Papelera: un simulador o un comando no se
            // pueden deshacer (`PlanMaximo.sinPapelera`). El plan ya los deja fuera; esto es por si llegan igual.
            if maximo && el.retiraEntornoPrincipal {
                omitidos.append("\(el.nombre) · Se conserva el entorno principal de Codex para evitar su reinstalación.")
                continue
            }
            if maximo && PlanMaximo.sinPapelera(el) {
                omitidos.append("\(el.nombre): no pasa por la Papelera y no es Seguro, así que «Liberar al máximo» no lo toca. Si lo quieres quitar, hazlo con «Limpiar», que avisa aparte de lo que no pasa por la Papelera.")
                continue
            }

            // Comprobación de último momento: puede que una app se haya abierto, o que un programa haya abierto algo
            // de aquí, después del análisis. Si hace unos segundos que se miró, se vuelve a mirar.
            let deAndroid = SesionAndroidTemporal.esDeSesion(el)
            if deAndroid || ModulosClang.esGrupo(el) || PruebasOpenBot.esGrupo(el) || el.planBun != nil
                || CachesMaximo200.reconoce(el)
                || ArchivosMaximo.reconoce(el) || CacheBun.reconoce(el)
                || OptimizacionSIGA.esGrupo(el) || Date().timeIntervalSince(capturados) > vigenciaProcesos {
                procesos = capturar()
                capturados = Date()
            }
            // Sin saber qué está funcionando no se toca nada: podría estar en uso.
            guard procesos.fiable else {
                omitidos.append("\(el.nombre): no pude comprobar qué programas están funcionando, así que no lo toqué. Vuelve a limpiar en un momento.")
                continue
            }
            if let quien = procesos.quienUsa(el) {
                // Qué proceso y qué ruta, para que se sepa qué cerrar (o que no hace falta: un servicio de macOS).
                omitidos.append("\(el.nombre): \(procesos.porQueSeSalta(el) ?? "\(quien) lo está usando. Ciérralo y vuelve a limpiar.")")
                continue
            }
            guard !deAndroid || (maximo && SesionAndroidTemporal.sigueValido(el, procesos: procesos)) else {
                omitidos.append("\(el.nombre) · La sesión de Android cambió, está en uso o requiere Máximo. La conservé.")
                continue
            }
            guard !PruebasOpenBot.esGrupo(el) || PruebasOpenBot.permite(el, maximo: maximo, procesos: procesos) else {
                omitidos.append("\(el.nombre) · Las pruebas de OpenBot cambiaron, siguen en uso o requieren Máximo.")
                continue
            }
            guard !OptimizacionSIGA.esGrupo(el) || OptimizacionSIGA.permite(el, maximo: maximo, procesos: procesos) else {
                omitidos.append("\(el.nombre) · La prueba de SIGA cambió, sigue en uso o requiere Máximo.")
                continue
            }
            guard CacheBun.permite(el, maximo: maximo, procesos: procesos) else {
                omitidos.append("\(el.nombre) · Bun está activo o cambiaron la caché, los enlaces o el proyecto.")
                continue
            }
            guard CargoVerificado.permite(el, maximo: maximo, procesos: procesos) else {
                omitidos.append("\(el.nombre) · Cargo está en uso o cambiaron los paquetes. Se conservan las fuentes.")
                continue
            }
            if ArchivosMaximo.reconoce(el), !ArchivosMaximo.vigente(el, maximo: maximo, procesos: procesos) {
                omitidos.append("\(el.nombre) · El contenido cambió, está en uso o requiere Máximo.")
                continue
            }
            guard CachesMaximo200.permite(el, procesos: procesos, maximo: maximo) else {
                omitidos.append("\(el.nombre) · La caché cambió, está en uso o requiere Máximo.")
                continue
            }
            guard ModulosClang.sigueValido(el, procesos: procesos) else {
                omitidos.append("\(el.nombre) · Hay actividad de compilación, candados o cambios en los módulos.")
                continue
            }
            guard Escaner.conservaRequisitosProyecto(el) else {
                omitidos.append("\(el.nombre) · Cambiaron los archivos necesarios para reconstruir el proyecto. Vuelve a analizar.")
                continue
            }
            guard CacheElectronAPFS.permiteRetirar(el, maximo: maximo, lote: elementos, exitosos: exitosos, procesos: procesos) else {
                omitidos.append("\(el.nombre) · Conservé la caché de Electron porque cambió o no se retiraron sus dependencias en Máximo.")
                continue
            }
            // Lo que solo se ofrece por llevar un tiempo quieto (intermedios de compilación, transformaciones de Gradle):
            // si algo cambió dentro después del análisis, se está usando otra vez. Los archivos quietos (`horasQuieto`) se
            // miran uno por uno más abajo: uno que cambió no deja fuera a los demás.
            if let analizado = el.cambioAnalizado, el.accion == .borrar, el.horasQuieto == nil {
                let limite = Int(analizado.timeIntervalSince1970)
                if Fechas.ultimoCambio(el.rutas.map(\.path), despuesDe: limite) > limite {
                    omitidos.append("\(el.nombre): algo cambió dentro después del análisis (¿se está compilando?). Vuelve a analizar y limpia otra vez.")
                    continue
                }
            }
            // Lo de /tmp que se ofreció porque sus resultados también están en tus carpetas: esas copias tienen que seguir
            // ahí, iguales, y no irse con esta misma limpieza. Si no, sus resultados serían lo único que queda.
            if let falta = el.copiasExigidas.first(where: { c in quitadas.contains(c.ruta) || Totales.dentroDe(c.ruta, quitadas) }) {
                omitidos.append("\(el.nombre): la copia de \(Rutas.nombre(falta.de)) que hay en \(Formato.rutaCorta(Rutas.padre(falta.ruta))) también se limpia ahora, así que no lo toqué (sería lo único que queda). Vuelve a analizar.")
                continue
            }
            if let falta = el.copiasExigidas.first(where: { !$0.sigueIgual }) {
                omitidos.append("\(el.nombre): \(Rutas.nombre(falta.de)) ya no tiene su copia en \(Formato.rutaCorta(Rutas.padre(falta.ruta))) (se borró o cambió), así que no lo toqué. Vuelve a analizar.")
                continue
            }
            // Lo que no es 100 % seguro —o lo marcado a mano no auto-marcable en «Liberar al máximo»— nunca se elimina
            // sin pasar por la Papelera.
            let modoElemento: ModoLimpieza = (modo == .definitivo && (el.riesgo != .seguro || (maximo && !el.marcable))) ? .papelera : modo
            if modoElemento != modo && el.accion == .borrar { forzados += 1 }

            // Lo que ya se fue con otro elemento de esta limpieza (la misma carpeta en dos categorías) no se cuenta dos veces.
            // Se comprueba con lstat para no saltarse enlaces simbólicos rotos (Rutas.existe sigue el enlace y da false).
            let existeAlguno = el.rutas.contains { u in
                var st = stat()
                return lstat(u.path, &st) == 0
            }
            if el.accion == .borrar && !existeAlguno { continue }

            var ok = true
            var liberado = el.tamano
            switch el.accion {
            case .borrar:
                if let disco = el.imagenMontada {
                    Shell.ejecutar("/usr/bin/hdiutil", ["detach", disco, "-quiet"], limite: 30)
                }
                var saltados = 0
                var sinComprobar = 0
                var usadoAhora: String?
                var existian = 0
                let porOriginal = Dictionary(grouping: el.copiasExigidas, by: \.de)
                var retiradas = 0
                var rechazo: BorradoVerificado.Fallo?
                for (j, url) in el.rutas.enumerated() {
                    if cancelado() {
                        rechazo = .cancelado
                        break
                    }
                    var stExiste = stat()
                    guard lstat(url.path, &stExiste) == 0 else { continue }
                    existian += 1
                    // Un archivo quieto (la caché de un servicio que siempre está en marcha, un registro de una app abierta)
                    // se vuelve a mirar justo ahora: si se abrió, cambió o ya no es un archivo normal, se salta solo él.
                    if let horas = el.horasQuieto {
                        // Con una captura de hace unos segundos: limpiar miles de archivos puede tardar, y mientras tanto el
                        // servicio puede abrir otro (o una app con ventana empezar a usar su caché: lo que queda no se toca).
                        if Date().timeIntervalSince(capturados) > vigenciaProcesos {
                            procesos = capturar()
                            capturados = Date()
                            if procesos.fiable, usadoAhora == nil { usadoAhora = procesos.quienUsa(el) }
                        }
                        // Sin saber qué está abierto (no se sabe si alguien lo tiene abierto), o si ya usa la caché una
                        // app con ventana, no se toca.
                        guard procesos.fiable, usadoAhora == nil else {
                            sinComprobar += 1
                            liberado -= j < el.tamanosRutas.count ? el.tamanosRutas[j] : 0
                            continue
                        }
                        if !Quietos.sigueQuieto(url.path, horas: horas, hasta: el.cambioAnalizado, abiertos: procesos.abiertos) {
                            saltados += 1
                            liberado -= j < el.tamanosRutas.count ? el.tamanosRutas[j] : 0
                            continue
                        }
                    }
                    guard Seguridad.sePuedeBorrar(url) else {
                        errores.append("\(Formato.rutaCorta(url)): ruta protegida, no se tocó.")
                        ok = false
                        continue
                    }
                    let tamano = j < el.tamanosRutas.count ? el.tamanosRutas[j] : 0
                    // Lo que se libera al eliminarla: sin lo que comparte con clones que se quedan.
                    let libera = el.liberable(ruta: j)
                    // Una app nunca se elimina para siempre, ni en «Liberar al máximo»: va a la Papelera. Puede ser una
                    // versión que guardaste a propósito, y no se vuelve a descargar igual.
                    let modoRuta: ModoLimpieza = Self.esApp(url) ? .papelera : modoElemento
                    if modoRuta != modoElemento { appsAPapelera += 1 }
                    var verificado: BorradoVerificado?
                    do {
                        if modoRuta == .definitivo {
                            verificado = try BorradoVerificado(url, analizado: el.creadoParaAnalisis, cancelado: cancelado)
                        }
                        if url.path.contains("/Library/LaunchAgents/") {
                            Shell.ejecutar("/bin/launchctl", ["bootout", "gui/\(getuid())", url.path], limite: 10)
                        }
                        if modoRuta == .papelera {
                            var destinoEnPapelera: NSURL?
                            try fm.trashItem(at: url, resultingItemURL: &destinoEnPapelera)
                            if let destino = destinoEnPapelera?.path {
                                movimientos.append(Movimiento(original: url.path, enPapelera: destino, nombre: el.nombre, bytes: tamano).identificado())
                            }
                            enPapelera += tamano
                        } else if let verificado {
                            try verificado.ejecutar(copias: porOriginal, cancelado: cancelado) {
                                // Evitar una captura por archivo, también dentro de árboles grandes.
                                guard Date().timeIntervalSince(capturados) > vigenciaProcesos else { return procesos.fiable }
                                procesos = capturar()
                                capturados = Date()
                                return procesos.fiable && procesos.quienUsa(el) == nil
                            }
                            eliminadas.append((url.path, libera))
                        }
                        retiradas += 1
                        registro.append("\(modoRuta == .papelera ? "papelera" : "eliminado")\t\(tamano)\t\(url.path)")
                    } catch let fallo as BorradoVerificado.Fallo {
                        rechazo = fallo
                        if let n = verificado?.retirados, n > 0 {
                            retiradas += 1
                            registro.append("retirada parcial\t0\t\(url.path) (\(n) entradas)")
                        }
                        // Ni reintentar con removeItem ni vaciar los hijos que acaban de aparecer.
                        break
                    } catch {
                        guard modoRuta == .papelera else {
                            rechazo = .incompleto
                            break
                        }
                        if Self.esApp(url) {
                            // Una app instalada con un instalador es del sistema: como el Finder, macOS pide la contraseña.
                            // Nunca se vacía por dentro: quedaría rota.
                            if modoRuta == .papelera, let destino = reciclar(url) {
                                movimientos.append(Movimiento(original: url.path, enPapelera: destino.path, nombre: el.nombre, bytes: tamano).identificado())
                                registro.append("papelera\t\(tamano)\t\(url.path)")
                                enPapelera += tamano
                            } else {
                                errores.append("\(url.lastPathComponent): macOS no me dejó moverla. Arrástrala a la Papelera desde Finder.")
                                ok = false
                            }
                            continue
                        }
                        // Algunas carpetas no se pueden mover enteras (permisos): se intenta con su contenido.
                        let parcial = trasladarContenidoAPapelera(de: url, registro: &registro)
                        movimientos += parcial.movimientos.map {
                            Movimiento(original: $0.0, enPapelera: $0.1, nombre: el.nombre, bytes: 0).identificado()
                        }
                        if !parcial.completo {
                            errores.append("\(Formato.rutaCorta(url)): \(error.localizedDescription)")
                            ok = false
                        } else {
                            enPapelera += tamano
                        }
                    }
                }
                if let rechazo {
                    ok = false
                    let mensaje = "\(el.nombre): \(rechazo.rawValue)"
                    if retiradas > 0 {
                        parciales.append("\(mensaje) Quedó parcialmente limpio. Vuelve a analizar.")
                    } else {
                        omitidos.append("\(mensaje) No lo toqué. Vuelve a analizar.")
                    }
                    if rechazo == .cancelado {
                        detenido = true
                        sinTerminar.append(el.nombre)
                    }
                } else if saltados + sinComprobar > 0 {
                    var partes: [String] = []
                    if saltados > 0 {
                        partes.append("\(saltados == 1 ? "un archivo se abrió o cambió" : "\(Formato.numero(saltados)) archivos se abrieron o cambiaron") desde el análisis y \(saltados == 1 ? "lo dejé como estaba" : "los dejé como estaban")")
                    }
                    if sinComprobar > 0 {
                        let cuantos = sinComprobar == 1 ? "un archivo" : "\(Formato.numero(sinComprobar)) archivos"
                        partes.append(usadoAhora.map { "\($0) empezó a usarlo mientras lo limpiaba y dejé \(cuantos) sin tocar" }
                                      ?? "no pude volver a comprobar qué programas están funcionando y dejé \(cuantos) sin tocar")
                    }
                    // Si no quedó nada que tocar, no se cuenta como limpiado (no se tocó); si se limpió lo demás, se dice
                    // aparte (`parciales`): sí se limpió.
                    if saltados + sinComprobar == existian {
                        omitidos.append("\(el.nombre): \(partes.joined(separator: "; ")). Vuelve a analizar más tarde.")
                        ok = false
                    } else {
                        parciales.append("\(el.nombre): \(partes.joined(separator: "; ")); lo demás sí lo limpié.")
                    }
                }
            case .eliminarSimulador(let udid):
                ok = Shell.ejecutar("/usr/bin/xcrun", ["simctl", "delete", udid], limite: 120).estado == 0
                if ok { registro.append("simulador eliminado\t\(el.tamano)\t\(udid)") }
                else { errores.append("\(el.nombre): no se pudo eliminar el simulador.") }
            case .vaciarSimulador(let udid):
                Shell.ejecutar("/usr/bin/xcrun", ["simctl", "shutdown", udid], limite: 60)
                ok = Shell.ejecutar("/usr/bin/xcrun", ["simctl", "erase", udid], limite: 120).estado == 0
                if ok { registro.append("simulador vaciado\t\(el.tamano)\t\(udid)") }
                else { errores.append("\(el.nombre): no se pudo borrar (¿está abierto el simulador?).") }
            case .eliminarRuntime(let id):
                ok = Shell.ejecutar("/usr/bin/xcrun", ["simctl", "runtime", "delete", id], limite: 300).estado == 0
                if ok { registro.append("sistema iOS eliminado\t\(el.tamano)\t\(id)") }
                else { errores.append("\(el.nombre): Xcode no pudo eliminarlo. Prueba desde Xcode › Ajustes › Componentes.") }
            case .vaciarPapelera:
                ok = vaciarPapelera()
                if ok { registro.append("papelera vaciada\t\(el.tamano)\t~/.Trash") }
                else { errores.append("No se pudo vaciar toda la Papelera. Dale Acceso total al disco a LimpiadorMac.") }
            case .compactarGit(let repo):
                // Si git está trabajando en el proyecto (commit, pull…), no se toca.
                if Rutas.existe(repo + "/.git/index.lock") || Rutas.existe(repo + "/.git/gc.pid") {
                    omitidos.append("\(el.nombre): git está trabajando en ese proyecto. Vuelve a limpiar cuando termine.")
                    continue
                }
                // Git escribe el historial empaquetado entero antes de borrar lo suelto: tiene que caber todo, con margen.
                let cuenta = HistorialGit.cuenta(repo)
                let necesario = ((cuenta["size"] ?? 0) + (cuenta["size-pack"] ?? 0)) * 1024 + 1_000_000_000
                guard libre() >= necesario else {
                    omitidos.append("\(el.nombre): para compactarlo hacen falta unos \(Formato.bytes(necesario)) libres (git escribe el historial empaquetado antes de borrar el suelto) y ahora no los hay. Libera otra cosa antes y vuelve a intentarlo.")
                    continue
                }
                let git = URL(fileURLWithPath: repo + "/.git")
                let paquetes = repo + "/.git/objects/pack"
                let temporalesPrevios = Set(HistorialGit.temporales(en: paquetes))
                let antes = Tamanos.de(git)
                // Solo empaqueta: sin podar commits inalcanzables, el reflog ni los worktrees (eso sí borraría cosas).
                // Desactiva fsmonitor y hooks del repositorio para no ejecutar código arbitrario de .git/config.
                let sinPodar = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                                "-c", "gc.pruneExpire=never", "-c", "gc.reflogExpire=never", "-c", "gc.reflogExpireUnreachable=never",
                                "-c", "gc.worktreePruneExpire=never", "-c", "gc.rerereResolved=never", "-c", "gc.rerereUnresolved=never"]
                let r = Shell.comando("/usr/bin/git", ["-C", repo] + sinPodar + ["gc", "--quiet"], limite: 1800)
                ok = r.estado == 0 && !r.agotado
                if !ok {
                    // Si git falla (sin espacio, o se detuvo por tiempo) deja a medias el paquete que escribía (tmp_pack_…),
                    // y con pruneExpire=never no lo recoge nunca: se borran los que dejó esta vez.
                    HistorialGit.borrarTemporales(en: paquetes, salvo: temporalesPrevios)
                }
                liberado = max(0, antes - Tamanos.de(git))
                if ok { registro.append("git compactado\t\(liberado)\t\(repo)") }
                else {
                    registro.append("git sin compactar\t0\t\(repo) (\(r.agotado ? "detenido por tiempo" : "estado \(r.estado)"))")
                    errores.append("\(el.nombre): git no pudo compactar el historial\(r.agotado ? " en 30 minutos y lo detuve" : ""). Tu historial sigue como estaba.")
                }
            case .borrarSueltos(let carpeta, let prefijo, let minHoras):
                // Solo en tu carpeta de temporales de macOS, y solo los sueltos de esa app.
                guard Rutas.temporalesDelSistema.contains(carpeta) else {
                    errores.append("\(el.nombre): no está en tu carpeta de temporales de macOS; no se tocó.")
                    ok = false
                    break
                }
                let r = borrarSueltos(en: carpeta, prefijo: prefijo, minHoras: minHoras, abiertos: procesos.abiertos)
                liberado = r.bytes
                if r.borrados > 0 { registro.append("temporales sueltos eliminados\t\(r.bytes)\t\(carpeta)/\(prefijo)XXXXXX (\(r.borrados))") }
                if r.fallos > 0 { errores.append("\(el.nombre): \(r.fallos) no se pudieron borrar.") }
                ok = r.borrados > 0 || r.fallos == 0
            case .comprimir(let compresion):
                if let plan = compresion.bun {
                    guard OptimizacionBun.permite(el, maximo: maximo, procesos: procesos),
                          !OptimizacionBun.conflicto(plan, borradas: quitadas.union(aUnir)) else {
                        omitidos.append("\(el.nombre) · El conjunto de Bun cambió, se retira o está en uso.")
                        continue
                    }
                }
                if let programa = compresion.programaMaximo {
                    guard maximo, el.prevision != nil, programa.vigente(compresion, uso: el.enUso, procesos: capturar()) else {
                        omitidos.append("\(el.nombre) · La compilación cambió, está en uso o requiere Máximo.")
                        continue
                    }
                }
                if let sesion = compresion.sesionTemporal {
                    guard maximo, el.prevision != nil, case .carpetaTemporal(_, let raiz) = el.enUso,
                          raiz == sesion, BibliotecaDePrueba.inactiva(sesion, procesos: capturar()) else {
                        omitidos.append("\(el.nombre) · La sesión requiere Máximo y debe estar inactiva.")
                        continue
                    }
                }
                let parte = 1 / Double(max(elementos.count, 1))
                // Una app solo se comprime si su firma es válida ahora: después se vuelve a comprobar y, si no lo fuera, se
                // deshace (así se sabe que el fallo sería de la compresión y no de antes).
                let app = compresion.apps && compresion.programaMaximo == nil ? compresion.raices.first : nil
                if let app {
                    progreso(Double(i) / Double(max(elementos.count, 1)), "\(el.nombre): compruebo su firma…")
                    let firma = FirmaDeCodigo.comprobar(app)
                    guard firma == .valida else {
                        let por: String
                        switch firma {
                        case .sinFirma: por = "no está firmada"
                        case .invalida(let motivo): por = "su firma ya no era válida antes de empezar (\(motivo))"
                        case .valida: por = ""
                        }
                        errores.append("\(el.nombre): \(por), así que no la toqué: no podría comprobar que sigue intacta después.")
                        ok = false
                        break
                    }
                }
                let r = Compresor.comprimir(compresion, progreso: { hechos, total, ahorro in
                    progreso((Double(i) + Double(hechos) / Double(max(total, 1))) * parte,
                             "\(el.nombre): \(Formato.numero(hechos)) de \(Formato.numero(total)) archivos · \(Formato.bytes(ahorro)) ahorrados")
                }, cancelado: cancelado, enUso: {
                    // Lo que no se debe tocar mientras algo funciona (el emulador): se vuelve a mirar antes de cada lote.
                    if let plan = compresion.bun { return OptimizacionBun.enUso(plan, procesos: capturar()) }
                    guard let uso = el.enUso else { return nil }
                    let actuales = capturar()
                    if let programa = compresion.programaMaximo, !programa.sinActividad(actuales) {
                        return "El proyecto se reactivó"
                    }
                    if let sesion = compresion.sesionTemporal, !BibliotecaDePrueba.inactiva(sesion, procesos: actuales) {
                        return "Una sesión de desarrollo se ha reactivado"
                    }
                    return actuales.fiable ? actuales.quienUsa(uso) : "No pude comprobar qué estaba en uso"
                }, excluir: aUnir, omitirArboles: quitadas, prevision: el.prevision)
                liberado = r.ahorro
                comprimido += r.ahorro
                for (raiz, x) in r.porRaiz.sorted(by: { $0.key < $1.key }) {
                    registro.append("comprimido\t\(x.ahorro)\t\(raiz) (\(x.archivos) \(x.archivos == 1 ? "archivo" : "archivos"))")
                }
                if let quien = r.enUsoPor {
                    omitidos.append("\(el.nombre): \(quien) empezó a usarlo y paré\(r.comprimidos > 0 ? " a mitad" : ""). Ciérralo y vuelve a limpiar.")
                }
                if r.sinEspacio {
                    errores.append("\(el.nombre): paré porque quedaba poco espacio libre. Cada archivo se copia comprimido antes de cambiarlo por el original, y siempre dejo al menos 2 GB libres de margen.")
                }
                if !r.fallos.isEmpty {
                    errores += r.fallos.prefix(5).map { "\(el.nombre): \($0)" }
                    if r.fallos.count > 5 { errores.append("\(el.nombre): y \(r.fallos.count - 5) archivos más que dejé como estaban.") }
                }
                // Una compresión anterior se cortó y dejó copias que no coinciden con su original (si no se avisó ya al empezar).
                let guardadas = r.copiasGuardadas.filter { !restos.guardados.contains($0) }
                if let primera = guardadas.first {
                    errores.append("\(el.nombre): " + Self.avisoDeRestos(guardadas, de: "una compresión", en: Rutas.padre(Rutas.padre(primera))))
                }
                if r.detenido {
                    detenido = true
                    sinTerminar.append(r.comprimidos > 0 ? "\(el.nombre) (a mitad)" : el.nombre)
                }
                if r.sinPermiso {
                    sinPermisoApps = true
                    errores.append("\(el.nombre): macOS no me deja modificar apps. Activa LimpiadorMac en Ajustes › Privacidad y seguridad › Gestión de apps y vuelve a limpiar; \(r.comprimidos > 0 ? "lo que ya estaba comprimido se queda así y lo demás, como estaba" : "no toqué nada de la app").")
                }
                var firmaBien = true
                if let programa = compresion.programaMaximo, r.comprimidos > 0,
                   !programa.verificarFinal(r, procesos: capturar(), errores: &errores, registro: &registro) {
                    firmaBien = false
                    comprimido = max(0, comprimido - liberado)
                    liberado = 0
                }
                if let app {
                    let appReal = Rutas.real(URL(fileURLWithPath: app))
                    if r.comprimidos > 0 {
                        let erroresAntes = errores.count
                        let deshecho = comprobarApp(app, el, r, progreso: { progreso(Double(i) / Double(max(elementos.count, 1)), $0) },
                                                    errores: &errores, registro: &registro)
                        if deshecho > 0 || errores.count > erroresAntes {
                            // Se descomprimió o la firma quedó dañada: no cuenta como éxito.
                            firmaBien = false
                            appsFirmaValida.remove(appReal)
                            liberado = max(0, liberado - deshecho)
                            comprimido = max(0, comprimido - deshecho)
                        } else {
                            appsComprimidas.append(app)
                            appsFirmaValida.insert(appReal)
                        }
                    } else {
                        appsFirmaValida.insert(appReal)
                    }
                }
                ok = firmaBien && (r.comprimidos > 0 || (r.fallos.isEmpty && !r.sinEspacio && r.enUsoPor == nil && !r.detenido && !r.sinPermiso))
            case .clonar(let union):
                // Si la unión modifica archivos dentro de una app propia (`apps == true`), exigimos firma de código
                // válida antes de empezar y de nuevo dentro de `antesDeConfirmar` justo antes de borrar ningún original
                // (si fallara, `Clonador.unir` devuelve todos los archivos originales atómicamente).
                let appsAfectadas: [String] = {
                    guard union.apps else { return [] }
                    var vistas = Set<String>()
                    var lista: [String] = []
                    let todasRutas = [union.original.ruta]
                        + union.otros.map(\.original.ruta)
                        + union.todasLasCopias.map(\.ruta)
                    for ruta in todasRutas {
                        let real = Rutas.real(URL(fileURLWithPath: ruta))
                        if let app = Seguridad.appPropia(real), vistas.insert(app).inserted {
                            lista.append(app)
                        }
                    }
                    return lista
                }()
                if union.apps {
                    guard !appsAfectadas.isEmpty else {
                        errores.append("\(el.nombre): no pude identificar la app propia para comprobar su firma, así que no la toqué.")
                        ok = false
                        break
                    }
                    var firmaPreviaOk = true
                    for app in appsAfectadas where !appsFirmaValida.contains(app) {
                        progreso(Double(i) / Double(max(elementos.count, 1)), "\(el.nombre): compruebo su firma…")
                        let firma = FirmaDeCodigo.comprobar(app)
                        guard firma == .valida else {
                            let por: String
                            switch firma {
                            case .sinFirma: por = "no está firmada"
                            case .invalida(let motivo): por = "su firma ya no era válida antes de empezar (\(motivo))"
                            case .valida: por = ""
                            }
                            errores.append("\(el.nombre): \(por), así que no la toqué: no podría comprobar que sigue intacta después.")
                            firmaPreviaOk = false
                            break
                        }
                        appsFirmaValida.insert(app)
                    }
                    guard firmaPreviaOk else {
                        ok = false
                        break
                    }
                }
                final class CajaFalloFirma { var fallo: (app: String, motivo: String)? }
                let cajaFallo = CajaFalloFirma()
                let progresoFirma = Double(i) / Double(max(elementos.count, 1))
                let nombreEl = el.nombre
                if !appsAfectadas.isEmpty {
                    progreso(progresoFirma, "\(nombreEl): uniendo copias y comprobando firma…")
                }
                let validadorFirma: (() -> Bool)? = appsAfectadas.isEmpty ? nil : {
                    for app in appsAfectadas {
                        let firma = FirmaDeCodigo.comprobar(app)
                        if firma != .valida {
                            var motivo = "ya no tiene firma"
                            if case .invalida(let m) = firma { motivo = m }
                            cajaFallo.fallo = (app, motivo)
                            return false
                        }
                    }
                    return true
                }
                let r = Clonador.unir(union, antesDeConfirmar: validadorFirma)
                for u in r.unidas {
                    registro.append("unido\t\(u.ahorro)\t\(u.ruta) (clon de \(u.fuente))")
                }
                if r.abiertas > 0 {
                    omitidos.append("\(el.nombre): \(r.abiertas == 1 ? "una copia estaba abierta" : "\(r.abiertas) copias estaban abiertas") y \(r.abiertas == 1 ? "la dejé" : "las dejé") como estaban. Ciérralas y vuelve a limpiar.")
                }
                if r.cambiaron > 0 && r.unidas.isEmpty {
                    omitidos.append("\(el.nombre): algo cambió desde el análisis, así que no uní nada. Vuelve a analizar y limpia otra vez.")
                }
                if r.sinPermiso {
                    sinPermisoApps = true
                    if union.apps {
                        errores.append("\(el.nombre): macOS no me deja modificar apps. Activa LimpiadorMac en Ajustes › Privacidad y seguridad › Gestión de apps y vuelve a limpiar; \(r.unidas.isEmpty ? "no toqué nada de la app" : "lo que ya se unió se queda así y lo demás, como estaba").")
                    }
                }
                errores += r.fallos.prefix(5).map { "\(el.nombre): \($0)" }
                if r.fallos.count > 5 { errores.append("\(el.nombre): y \(r.fallos.count - 5) copias más que dejé como estaban.") }
                let guardadas = r.copiasGuardadas.filter { !restos.guardados.contains($0) }
                if let primera = guardadas.first {
                    errores.append("\(el.nombre): " + Self.avisoDeRestos(guardadas, de: "una unión de copias", en: Rutas.padre(primera)))
                }
                let firmaBien = !r.revertidoPorValidacion
                if r.revertidoPorValidacion {
                    for app in appsAfectadas { appsFirmaValida.remove(app) }
                    let appNombre = cajaFallo.fallo.map { Rutas.nombre($0.app) } ?? el.nombre
                    let motivo = cajaFallo.fallo?.motivo ?? "la firma dejó de validar"
                    errores.append("\(el.nombre): al comprobar la firma de \(appNombre) antes de confirmar (\(motivo)), devolví todos los archivos originales intactos; no se perdió nada.")
                    if let fallo = cajaFallo.fallo {
                        registro.append("firma inválida al unir (revertido)\t0\t\(fallo.app) (\(fallo.motivo))")
                    }
                }
                if union.apps && firmaBien && !r.unidas.isEmpty {
                    // Registrar en `AppsComprimidas` los clones que heredaron `UF_COMPRESSED` para que
                    // «Descomprimir una app» pueda revertir todos los archivos comprimidos de la app.
                    var heredadosPorApp: [String: [String]] = [:]
                    for u in r.unidas {
                        let realRuta = Rutas.real(URL(fileURLWithPath: u.ruta))
                        guard let estado = Compresor.EstadoArchivo(ruta: realRuta),
                              (estado.banderas & UInt32(UF_COMPRESSED)) != 0 else { continue }
                        if let app = appsAfectadas.first(where: { realRuta.hasPrefix($0 + "/") }) {
                            heredadosPorApp[app, default: []].append(realRuta)
                        }
                    }
                    for (app, archivosHeredados) in heredadosPorApp where !archivosHeredados.isEmpty {
                        let info = NSDictionary(contentsOfFile: app + "/Contents/Info.plist")
                        var id = ""
                        if case .appInstalada(_, let i, _) = el.enUso {
                            id = i
                        } else if let bundleID = info?["CFBundleIdentifier"] as? String {
                            id = bundleID
                        }
                        let nombreApp = el.dueno
                            ?? (info?["CFBundleDisplayName"] as? String)
                            ?? URL(fileURLWithPath: app).deletingPathExtension().lastPathComponent
                        AppsComprimidas.apuntar(app: app, nombre: nombreApp, identificador: id,
                                                version: AppsPropias.version(de: app), archivos: archivosHeredados)
                        if !appsComprimidas.contains(app) { appsComprimidas.append(app) }
                    }
                }
                if firmaBien {
                    liberado = r.ahorro
                    comprimido += r.ahorro
                    unido += r.ahorro
                } else {
                    liberado = 0
                }
                ok = firmaBien && (!r.unidas.isEmpty || (r.fallos.isEmpty && r.abiertas == 0 && r.cambiaron == 0 && !r.sinPermiso))
            case .quitarDescarga(let q):
                let r = Nube.quitar(q, cancelado: cancelado)
                liberado = r.bytes
                quitadoDeICloud += r.bytes
                // Uno por línea: así se sabe qué archivos quedaron solo en iCloud (se descargan al abrirlos).
                for ruta in r.archivos { registro.append("solo en iCloud\t0\t\(ruta)") }
                if r.quitados > 0 { registro.append("copias locales de iCloud quitadas\t\(r.bytes)\t\(r.quitados) archivos") }
                if r.cambiaron + r.abiertos > 0 {
                    let n = r.cambiaron + r.abiertos
                    omitidos.append("\(el.nombre): \(n == 1 ? "un archivo cambió, se abrió o se está subiendo" : "\(n) archivos cambiaron, se abrieron o se están subiendo") desde el análisis; \(n == 1 ? "lo dejé descargado" : "los dejé descargados").")
                }
                errores += r.fallos.prefix(5).map { "\(el.nombre): \($0)" }
                if r.fallos.count > 5 { errores.append("\(el.nombre): y \(r.fallos.count - 5) archivos más que siguen descargados.") }
                ok = r.quitados > 0 || (r.fallos.isEmpty && r.abiertos == 0 && r.cambiaron == 0)
            case .comando(let programa, let argumentos, let entorno, let limite):
                let linea = el.accion.lineaDeComando ?? programa
                // Si el programa ya no está, se dice y no se intenta nada más.
                guard FileManager.default.isExecutableFile(atPath: programa) else {
                    errores.append("\(el.nombre): no encontré «\(Rutas.nombre(programa))» (\(programa)), así que no ejecuté «\(linea)».")
                    ok = false
                    break
                }
                // Un cask que se ofreció porque su app no estaba: si ahora vuelve a estar (se reinstaló a mano), «brew
                // uninstall --cask» la borraría con él, sin pasar por la Papelera.
                if programa.hasSuffix("/brew"), argumentos.starts(with: ["uninstall", "--cask"]),
                   let app = el.rutas.lazy.compactMap({ Escaner.appDeCaskQueVolvio($0.path) }).first {
                    omitidos.append("\(el.nombre): \(Rutas.nombre(app)) vuelve a estar en \(Formato.rutaCorta(Rutas.padre(app))) y «\(linea)» la borraría, así que no lo ejecuté. Vuelve a analizar.")
                    ok = false
                    break
                }
                // Compactar una base: tiene que seguir ahí (si no, sqlite3 crearía una vacía) y hace falta espacio libre
                // para CoW del clon de respaldo + archivo temporal de VACUUM + WAL, más margen de 1 GB.
                var respaldo: RespaldoDeBase?
                if programa.hasSuffix("/sqlite3"), let base = argumentos.first(where: { !$0.hasPrefix("-") }) {
                    guard Rutas.existe(base) else {
                        omitidos.append("\(el.nombre): la base ya no está, así que no hice nada.")
                        ok = false
                        break
                    }
                    let pesoBase = Tamanos.recorriendo(base)
                        + (Rutas.existe(base + "-wal") ? Tamanos.recorriendo(base + "-wal") : 0)
                    guard libre() > pesoBase * 2 + 1_000_000_000 else {
                        errores.append("\(el.nombre): no hay espacio libre suficiente para compactarla (hace falta el doble de lo que ocupa con su diario, más 1 GB).")
                        ok = false
                        break
                    }
                    let preparado = RespaldoDeBase.preparar(base)
                    guard let listo = preparado.respaldo else {
                        errores.append("\(el.nombre): \(preparado.fallo ?? "no pude guardar un respaldo de la base"). No la compacté.")
                        ok = false
                        break
                    }
                    respaldo = listo
                }
                // Lo que ocupa ahora cada cosa que el comando debería quitar: lo que desaparezca es lo liberado.
                let antes = el.rutas.map { ($0.path, Rutas.existe($0) ? Tamanos.recorriendo($0.path) : 0) }
                progreso(Double(i) / Double(max(elementos.count, 1)), "\(el.nombre): \(linea)…")
                let r = Shell.comando(programa, argumentos, entorno: entorno, limite: limite)
                // La base compactada tiene que pasar «PRAGMA integrity_check»: si no, vuelve a como estaba (y no cuenta nada).
                var devuelta = false
                if let respaldo {
                    switch respaldo.comprobar() {
                    case .bien: registro.append("base comprobada\t0\t\(respaldo.base) (integrity_check: ok; respaldo quitado)")
                    case .devuelta:
                        devuelta = true
                        registro.append("base devuelta\t0\t\(respaldo.base) (integrity_check no dio «ok»: restaurado el respaldo)")
                        errores.append("\(el.nombre): después de compactarla, SQLite no la daba por buena, así que la dejé como estaba (con el respaldo que guardé antes). No se perdió nada.")
                    case .sinDevolver(let motivo):
                        devuelta = true
                        registro.append("base sin comprobar\t0\t\(respaldo.base) (\(motivo))")
                        errores.append("\(el.nombre): \(motivo)")
                    }
                }
                // Lo que desaparece cuenta entero; lo que encoge (una base compactada), lo que encogió.
                let quitado = antes.reduce(Int64(0)) { s, a in
                    s + max(0, a.1 - (Rutas.existe(a.0) ? Tamanos.recorriendo(a.0) : 0))
                }
                // Si no quita rutas que se vean (Docker guarda todo en su disco virtual), lo que dice el propio comando.
                liberado = devuelta ? 0 : quitado > 0 ? quitado : Self.recuperado(segun: r.salida) ?? 0
                ok = r.estado == 0 && !r.agotado && !devuelta
                registro.append("comando\t\(liberado)\t\(([programa] + argumentos).joined(separator: " ")) (\(r.agotado ? "detenido por tiempo" : "estado \(r.estado)"))")
                for l in r.salida.split(separator: "\n").suffix(40) { registro.append("salida\t0\t\(l.prefix(300))") }
                if r.agotado {
                    errores.append("\(el.nombre): «\(linea)» tardó más de \(Int(limite)) s y lo detuve. Lo que ya hizo se queda hecho; su salida está en el historial.")
                } else if r.estado != 0 {
                    let ultima = r.salida.split(separator: "\n").last.map { ": \($0.prefix(200))" } ?? ""
                    errores.append("\(el.nombre): «\(linea)» terminó con un error (\(r.estado))\(ultima). No lo reintenté; su salida está en el historial.")
                }
            }
            if ok {
                limpiados += 1
                bytes += liberado
                exitosos.insert(el.id)
                if el.accion != .borrar { liberadoAparte += liberado }
            }
        }
        progreso(1, "Midiendo el espacio liberado…")

        Historial.registrar(registro)
        let enEsta = movimientos.isEmpty ? nil : LimpiezaGuardada(fecha: Date(), movimientos: movimientos)
        if let enEsta { Historial.guardarUltima(enEsta) }
        // Una carpeta y algo de dentro eliminados a la vez cuentan una vez.
        let calculado = Totales.sinRepetir(eliminadas) + liberadoAparte
        // Si no se eliminó nada para siempre (todo fue a la Papelera), no hay nada que esperar.
        let libreDespues = eliminadas.isEmpty && liberadoAparte == 0 ? InfoDisco.libreAhora() : Medidor.estabilizar()
        progreso(1, "Listo")
        var r = ResultadoLimpieza(elementosLimpiados: limpiados, bytesLimpiados: bytes,
                                  libreAntes: libreAntes, libreDespues: libreDespues,
                                  errores: errores, modo: modo, omitidos: omitidos,
                                  forzadosAPapelera: forzados, restaurables: movimientos.count, exitosos: exitosos)
        r.appsAPapelera = appsAPapelera
        r.parciales = parciales
        r.liberadoCalculado = calculado
        r.enPapelera = enPapelera
        r.comprimido = comprimido
        r.unido = unido
        r.instantaneas = instantaneas
        r.detenido = detenido
        r.sinTerminar = sinTerminar
        r.maximo = maximo
        r.purgable = InfoDisco.actual().purgable
        r.volveraACrecer = PlanMaximo.volveraACrecer(elementos.filter { exitosos.contains($0.id) })
        r.papelera = enEsta
        r.appsComprimidas = appsComprimidas
        r.sinPermisoApps = sinPermisoApps
        r.quitadoDeICloud = quitadoDeICloud
        return r
    }

    /// Recoge lo que dejaron una compresión o una unión que se cortaron (ver `Compresor.recogerTodosLosRestos` y
    /// `Clonador.recogerRestos`): en las carpetas de trabajo de la app, en las raíces donde se estaba comprimiendo, en las
    /// de lo que se va a comprimir ahora y en `ademas`. Solo se borra lo que está repetido (su archivo sigue en su sitio,
    /// con el mismo contenido); lo demás se queda y se avisa. `guardados` es lo que se dejó; `avisos`, cómo se dice.
    static func recogerRestos(_ elementos: [Elemento], ademas: [String] = [],
                              progreso: @Sendable (Double, String) -> Void = { _, _ in })
        -> (guardados: Set<String>, avisos: [String]) {
        let raices = ademas + elementos.flatMap { el -> [String] in
            if case .comprimir(let c) = el.accion, !c.apps { return c.raices }
            return []
        }
        if Compresor.puedeHaberRestos || Clonador.puedeHaberRestos || !ademas.isEmpty {
            progreso(0, "Recojo lo que dejó una limpieza que se cortó…")
        }
        let deCompresion = Compresor.recogerTodosLosRestos(ademas: raices)
        let deUnion = Clonador.recogerRestos()
        var avisos: [String] = []
        if let primera = deCompresion.first {
            avisos.append(avisoDeRestos(deCompresion, de: "una compresión", en: Rutas.padre(Rutas.padre(primera))))
        }
        if let primera = deUnion.first {
            avisos.append(avisoDeRestos(deUnion, de: "una unión de copias", en: Rutas.padre(primera)))
        }
        return (Set(deCompresion + deUnion), avisos)
    }

    /// «Una compresión anterior se cortó y dejó 2 archivos (a.jsonl y b.jsonl) que no coinciden con los tuyos…».
    static func avisoDeRestos(_ guardados: [String], de que: String, en carpeta: String) -> String {
        let n = guardados.count
        let nombres = Formato.listaCorta(guardados.map { Rutas.nombre($0) }, maximo: 3)
        return "\(que.prefix(1).uppercased() + que.dropFirst()) anterior se cortó y dejó \(n == 1 ? "un archivo" : "\(n) archivos") (\(nombres)) que no \(n == 1 ? "coincide" : "coinciden") con \(n == 1 ? "el tuyo" : "los tuyos"). No \(n == 1 ? "lo" : "los") borré: \(n == 1 ? "está" : "están") en \(Formato.rutaCorta(carpeta)); revísa\(n == 1 ? "lo" : "los") antes de borrar\(n == 1 ? "lo" : "los")."
    }

    /// Después de comprimir una app: si su firma ya no valida, la descomprime al momento (los archivos que se acaban de
    /// comprimir) y lo explica; si valida, apunta qué se comprimió para poder deshacerlo más tarde (`AppsComprimidas`).
    /// Devuelve lo que volvió a ocupar al descomprimirla (0 si la firma valida).
    static func comprobarApp(_ app: String, _ el: Elemento, _ r: Compresor.Resultado, progreso: (String) -> Void,
                                     errores: inout [String], registro: inout [String]) -> Int64 {
        progreso("\(el.nombre): compruebo su firma…")
        let firma = FirmaDeCodigo.comprobar(app)
        if firma == .valida {
            var id = ""
            if case .appInstalada(_, let i, _) = el.enUso { id = i }
            AppsComprimidas.apuntar(app: app, nombre: el.dueno ?? el.nombre, identificador: id,
                                    version: AppsPropias.version(de: app), archivos: r.archivos)
            return 0
        }
        var motivo = "ya no tiene firma"
        if case .invalida(let m) = firma { motivo = m }
        progreso("\(el.nombre): su firma no valida; la descomprimo…")
        let d = Compresor.descomprimir(r.archivos, raiz: app, apps: true)
        for (raiz, x) in d.porRaiz { registro.append("descomprimido\t\(d.aumento)\t\(raiz) (\(x.archivos) archivos: su firma no validaba)") }
        let ahora = FirmaDeCodigo.comprobar(app)
        errores.append("\(el.nombre): después de comprimirla, macOS no validaba su firma (\(motivo)), así que la descomprimí al momento (\(Formato.numero(d.comprimidos)) de \(Formato.numero(r.archivos.count)) archivos)"
                       + (ahora == .valida ? " y su firma vuelve a ser válida." : ". Su firma sigue sin validar: reinstálala desde su web para estar seguro."))
        return d.aumento
    }

    /// Es una app (.app): nunca se elimina para siempre, siempre va a la Papelera.
    static func esApp(_ url: URL) -> Bool { url.pathExtension.lowercased() == "app" }

    /// Lo que un comando dice que liberó («Total reclaimed space: 1.2GB», como lo escribe Docker), si lo dice.
    static func recuperado(segun salida: String) -> Int64? {
        for linea in salida.split(separator: "\n").reversed() {
            guard let r = linea.range(of: "reclaimed space:", options: .caseInsensitive) else { continue }
            return Formato.bytes(deTexto: String(linea[r.upperBound...]))
        }
        return nil
    }

    /// Elimina (sin pasar por la Papelera: son miles de archivos de unos KB) los temporales sueltos de una app que llevan
    /// `minHoras` sin cambios. Los vuelve a listar ahora mismo: lo que se creó o se abrió después del análisis se salta.
    static func borrarSueltos(en carpeta: String, prefijo: String, minHoras: Double, abiertos: ArchivosAbiertos)
        -> (borrados: Int, bytes: Int64, fallos: Int) {
        var borrados = 0
        var bytes: Int64 = 0
        var fallos = 0
        for s in TemporalesSueltos.listar(en: carpeta, prefijo: prefijo, minHoras: minHoras, abiertos: abiertos).viejos
        where Seguridad.sePuedeBorrar(URL(fileURLWithPath: s.ruta)) {
            if unlink(s.ruta) == 0 {
                borrados += 1
                bytes += s.bytes
            } else if errno != ENOENT {   // si ya no está (la app lo borró), no es un fallo
                fallos += 1
            }
        }
        return (borrados, bytes, fallos)
    }

    /// Mueve a la Papelera como lo hace el Finder: si hace falta, macOS pide la contraseña de administrador.
    private static func reciclar(_ url: URL) -> URL? {
        final class Caja: @unchecked Sendable { var destino: URL? }
        let caja = Caja()
        let listo = DispatchSemaphore(value: 0)
        NSWorkspace.shared.recycle([url]) { nuevas, error in
            if error == nil { caja.destino = nuevas[url] }
            listo.signal()
        }
        // Margen para que la persona escriba su contraseña.
        _ = listo.wait(timeout: .now() + 300)
        return caja.destino
    }

    private static func trasladarContenidoAPapelera(de url: URL, registro: inout [String]) -> (completo: Bool, movimientos: [(String, String)]) {
        // Nunca seguir enlaces simbólicos al vaciar una carpeta: lstat tiene que confirmar un directorio real.
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR,
              let hijos = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil),
              !hijos.isEmpty else { return (false, []) }
        var completo = true
        var movimientos: [(String, String)] = []
        for hijo in hijos {
            guard Seguridad.sePuedeBorrar(hijo) else { completo = false; continue }
            do {
                var destino: NSURL?
                try FileManager.default.trashItem(at: hijo, resultingItemURL: &destino)
                if let d = destino?.path { movimientos.append((hijo.path, d)) }
                registro.append("papelera\t0\t\(hijo.path)")
            } catch { completo = false }
        }
        return (completo, movimientos)
    }

    static func vaciarPapelera() -> Bool {
        let trash = Rutas.enHome(".Trash")
        var st = stat()
        guard lstat(trash.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(),
              let hijos = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) else {
            return false
        }
        var todo = true
        for h in hijos {
            do { try FileManager.default.removeItem(at: h) } catch { todo = false }
        }
        if todo { Historial.olvidarUltima() }   // solo si se vació entera; si quedó algo, conservar Deshacer
        return todo
    }

    static func tamanoPapelera() -> Int64 {
        Tamanos.de(Rutas.enHome(".Trash"))
    }

    /// Lo que pasó al vaciar solo lo de una limpieza.
    struct VaciadoParcial {
        var borrados = 0
        var bytes: Int64 = 0
        /// macOS no dejó borrar (sin «Acceso total al disco» la Papelera está protegida).
        var sinPermiso = 0
        /// Ya no estaba, o en su sitio hay otra cosa (se vació la Papelera y se tiró algo con el mismo nombre).
        var noEstaban = 0
        var errores: [String] = []
    }

    /// Borra para siempre de la Papelera solo lo que movió una limpieza (`l.movimientos`), y solo si cada cosa sigue
    /// siendo la que se movió: directamente dentro de la Papelera y con el mismo disco y número de archivo que cuando se
    /// movió. Lo demás que haya en la Papelera no se toca. `papelera` solo se cambia en las pruebas.
    static func vaciarSoloEsta(_ l: LimpiezaGuardada, papelera: URL = Rutas.enHome(".Trash")) -> VaciadoParcial {
        var r = VaciadoParcial()
        var registro: [String] = []
        let carpeta = Rutas.real(papelera)
        for m in l.movimientos {
            let ruta = URL(fileURLWithPath: m.enPapelera)
            var st = stat()
            guard Rutas.real(URL(fileURLWithPath: Rutas.padre(m.enPapelera))) == carpeta, Rutas.nombre(m.enPapelera) != ".DS_Store",
                  lstat(m.enPapelera, &st) == 0, let inodo = m.inodo, let dispositivo = m.dispositivo,
                  st.st_ino == inodo, st.st_dev == dispositivo else {
                r.noEstaban += 1
                continue
            }
            do {
                try FileManager.default.removeItem(at: ruta)
                r.borrados += 1
                r.bytes += m.bytes
                registro.append("eliminado de la Papelera\t\(m.bytes)\t\(m.enPapelera) (de \(m.original))")
            } catch {
                let codigo = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? 0
                if (error as NSError).code == NSFileWriteNoPermissionError || codigo == Int(EPERM) || codigo == Int(EACCES) {
                    r.sinPermiso += 1
                } else {
                    r.errores.append("\(Rutas.nombre(m.enPapelera)): \(error.localizedDescription)")
                }
            }
        }
        Historial.registrar(registro)
        return r
    }

    /// El Finder borra solo lo que lleva 30 días en la Papelera (Ajustes del Finder › Avanzado).
    static var finderVaciaA30Dias: Bool {
        CFPreferencesCopyAppValue("FXRemoveOldTrashItems" as CFString, "com.apple.finder" as CFString) as? Bool ?? false
    }
}

/// La petición de detener una limpieza larga (comprimir puede tardar minutos), hecha desde la interfaz mientras la
/// limpieza sigue en otro hilo.
final class Cancelacion: @unchecked Sendable {
    private let candado = NSLock()
    private var pedida = false

    var pedido: Bool {
        candado.lock()
        defer { candado.unlock() }
        return pedida
    }

    func pedir() {
        candado.lock()
        pedida = true
        candado.unlock()
    }

    func reiniciar() {
        candado.lock()
        pedida = false
        candado.unlock()
    }
}

// MARK: - Deshacer e historial

struct Movimiento: Codable, Hashable {
    let original: String
    let enPapelera: String
    let nombre: String
    let bytes: Int64
    /// El disco y el número de archivo de lo movido, ya en la Papelera: así «Vaciar solo lo de esta limpieza» sabe que
    /// sigue siendo lo mismo (nil en las limpiezas guardadas antes de que existiera).
    var dispositivo: Int32? = nil
    var inodo: UInt64? = nil

    /// El mismo movimiento con el disco y el número de archivo de lo que quedó en la Papelera.
    func identificado() -> Movimiento {
        var m = self
        var st = stat()
        if lstat(enPapelera, &st) == 0 {
            m.dispositivo = st.st_dev
            m.inodo = st.st_ino
        }
        return m
    }
}

struct LimpiezaGuardada: Codable {
    let fecha: Date
    var movimientos: [Movimiento]

    var bytes: Int64 { movimientos.reduce(0) { $0 + $1.bytes } }
    var elementos: Int { Set(movimientos.map(\.nombre)).count }
}

/// Guarda la última limpieza (para poder deshacerla) y un registro de todo lo que se borró.
enum Historial {
    private static var carpeta: URL { Rutas.enHome("Library/Application Support/LimpiadorMac") }
    private static var ultima: URL { carpeta.appendingPathComponent("ultima-limpieza.json") }
    static var registroURL: URL { Rutas.enHome("Library/Logs/LimpiadorMac/historial.log") }
    /// Permite desactivar escrituras a `~/Library/Logs/LimpiadorMac/historial.log` durante pruebas unitarias aisladas.
    static var registroActivo = true

    static func guardarUltima(_ l: LimpiezaGuardada) {
        try? FileManager.default.createDirectory(at: carpeta, withIntermediateDirectories: true)
        let codificador = JSONEncoder()
        codificador.dateEncodingStrategy = .iso8601
        try? codificador.encode(l).write(to: ultima, options: .atomic)
    }

    /// La última limpieza, si todavía queda algo en la Papelera para devolver.
    static func cargarUltima() -> LimpiezaGuardada? {
        let decodificador = JSONDecoder()
        decodificador.dateDecodingStrategy = .iso8601
        guard let datos = try? Data(contentsOf: ultima),
              var l = try? decodificador.decode(LimpiezaGuardada.self, from: datos) else { return nil }
        l.movimientos = l.movimientos.filter { Rutas.existe($0.enPapelera) }
        return l.movimientos.isEmpty ? nil : l
    }

    static func olvidarUltima() {
        try? FileManager.default.removeItem(at: ultima)
    }

    /// Devuelve cada cosa a su sitio original.
    static func deshacer(_ l: LimpiezaGuardada) -> (restaurados: Int, bytes: Int64, errores: [String]) {
        let fm = FileManager.default
        var restaurados = 0
        var bytes: Int64 = 0
        var errores: [String] = []
        var lineas: [String] = []
        // Lo que no se pudo devolver pero sigue en la Papelera se recuerda, para intentarlo otra vez.
        var pendientes: [Movimiento] = []
        for m in l.movimientos {
            let origen = URL(fileURLWithPath: m.enPapelera)
            let destino = URL(fileURLWithPath: m.original)
            var stO = stat()
            guard lstat(origen.path, &stO) == 0 else {
                errores.append("\(Formato.rutaCorta(destino)): ya no está en la Papelera.")
                continue
            }
            if let dev = m.dispositivo, let ino = m.inodo, (Int64(stO.st_dev) != dev || stO.st_ino != ino) {
                errores.append("\(Formato.rutaCorta(destino)): lo que hay en la Papelera con ese nombre ya no es el mismo archivo.")
                continue
            }
            var stD = stat()
            guard lstat(destino.path, &stD) != 0 else {
                errores.append("\(Formato.rutaCorta(destino)): ya existe algo con ese nombre; está en la Papelera.")
                pendientes.append(m)
                continue
            }
            do {
                try fm.createDirectory(at: destino.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: origen, to: destino)
                restaurados += 1
                bytes += m.bytes
                lineas.append("restaurado\t\(m.bytes)\t\(m.original)")
            } catch {
                // Las apps de Aplicaciones instaladas por el sistema solo se pueden devolver desde el Finder.
                let pista = m.original.hasPrefix("/Applications/") ? " Ábrela en la Papelera y usa «Devolver» desde el Finder." : ""
                errores.append("\(Formato.rutaCorta(destino)): \(error.localizedDescription)\(pista)")
                pendientes.append(m)
            }
        }
        registrar(lineas)
        if pendientes.isEmpty { olvidarUltima() } else { guardarUltima(LimpiezaGuardada(fecha: l.fecha, movimientos: pendientes)) }
        return (restaurados, bytes, errores)
    }

    static func registrar(_ lineas: [String]) {
        guard registroActivo, !lineas.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: registroURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fecha = ISO8601DateFormatter().string(from: Date())
        let texto = lineas.map { "\(fecha)\t\($0)" }.joined(separator: "\n") + "\n"
        if let h = try? FileHandle(forWritingTo: registroURL) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data(texto.utf8))
        } else {
            try? Data(texto.utf8).write(to: registroURL)
        }
    }
}
