import Darwin
import Foundation

/// La confirmación identifica una instancia concreta de cada herramienta.
/// Otra ejecución del mismo programa, incluso con el mismo PID, es distinta.
struct BloqueoProyecto: Hashable, Sendable {
    struct Proceso: Hashable, Sendable {
        let pid: pid_t
        let uid: uid_t
        let ruta: String
        let segundos: UInt64
        let microsegundos: UInt64
        let trabajo: String
    }

    let nombre: String
    let raiz: String
    var elementos: [UUID]
    let procesos: [Proceso]
    fileprivate let dispositivo: dev_t
    fileprivate let inodo: ino_t
    fileprivate let rutas: [UUID: [String]]

    var descripcion: String {
        procesos.map { "\(Rutas.nombre($0.ruta)) (PID \($0.pid))" }.joined(separator: ", ")
    }
}

/// Solo el Bun del proyecto y, si está en la misma carpeta, un lector head
/// huérfano. Contar un argumento de línea de órdenes como uso puede proteger
/// un archivo, pero jamás identifica por sí solo un proceso que se pueda cerrar.
enum CierreProyectoMaximo {
    typealias Proceso = BloqueoProyecto.Proceso
    typealias Resultado = (libres: [Elemento], detalle: String, exito: Bool)

    /// Todas las operaciones externas se sustituyen juntas en las pruebas.
    struct Entorno {
        let capturar: () -> Procesos
        let identidad: (pid_t) -> Proceso?
        let android: (Procesos) -> Set<pid_t>
        let solicitar: (pid_t) -> Bool
        let salio: (pid_t) -> Bool
        let esperar: () -> Void
    }

    private static var sistema: Entorno {
        Entorno(capturar: { Procesos.capturar() }, identidad: identidad,
                android: { TrabajoAndroid($0).pids },
                solicitar: { kill($0, SIGTERM) == 0 },
                salio: { kill($0, 0) != 0 && errno == ESRCH },
                esperar: { Thread.sleep(forTimeInterval: 0.25) })
    }

    private static func identidad(_ pid: pid_t) -> Proceso? {
        let uid = getuid()
        guard uid != 0, uid == geteuid(), pid > 1, pid != getpid(), pid != getppid() else { return nil }
        var info = proc_bsdinfo(), cwd = proc_vnodepathinfo()
        let tam = Int32(MemoryLayout<proc_bsdinfo>.size)
        let largo = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        var ruta = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &cwd, largo) == largo,
              proc_pidpath(pid, &ruta, UInt32(ruta.count)) > 0,
              proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, tam) == tam,
              info.pbi_pid == UInt32(pid), info.pbi_ppid == 1,
              info.pbi_uid == uid, info.pbi_ruid == uid, info.pbi_svuid == uid,
              info.pbi_flags & UInt32(PROC_FLAG_CONTROLT | PROC_FLAG_PSUGID) == 0,
              info.pbi_start_tvsec > 0 else { return nil }
        let trabajo = withUnsafeBytes(of: cwd.pvi_cdir.vip_path) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return Proceso(pid: pid, uid: uid, ruta: String(cString: ruta), segundos: info.pbi_start_tvsec,
                       microsegundos: info.pbi_start_tvusec, trabajo: trabajo)
    }

    private static func esBun(_ ruta: String) -> Bool {
        if ruta == Rutas.enHome(".bun/bin/bun").path { return true }
        return ruta.range(of: #"^/(opt/homebrew|usr/local)/Cellar/bun/[0-9][0-9A-Za-z._-]*/bin/bun\z"#,
                          options: .regularExpression) != nil
    }

    private static func identificados(_ raiz: String, _ p: Procesos, _ entorno: Entorno,
                                      android: Set<pid_t>) -> [Proceso]? {
        let pids = p.abiertos.procesos(dentroDe: raiz, terminales: false)
        guard (1...2).contains(pids.count), android.isDisjoint(with: pids),
              p.editoresSinLeer.isEmpty, !p.gradleCompilando,
              !p.proyectosEnEditores.keys.contains(where: {
                  let r = raiz.lowercased()
                  return $0 == r || $0.hasPrefix(r + "/") || r.hasPrefix($0 + "/")
              }) else { return nil }
        var vistos: Set<pid_t> = [getpid()]
        var padre = getppid()
        while padre > 1 && vistos.insert(padre).inserted { padre = p.padres[padre] ?? 0 }
        guard vistos.isDisjoint(with: pids), !p.padres.values.contains(where: pids.contains),
              !p.apps.contains(where: { pids.contains($0.pid) }) else { return nil }

        // Si otra herramienta usa el proyecto a través de sus argumentos o
        // ejecuta un binario suyo, detener esta pareja no bastaría.
        let ruta = raiz.lowercased()
        guard !p.programas.contains(where: { $0.ruta.hasPrefix(raiz + "/") }) else { return nil }
        for (pid, linea) in zip(p.pidsDeLineas, p.lineas) where !pids.contains(pid) {
            if linea.hasSuffix(ruta) || linea.contains(ruta + "/") || linea.contains(ruta + " ") { return nil }
        }
        var bun: Proceso?, lector: Proceso?
        for pid in pids {
            guard pid > 1, p.padres[pid] == 1, let programa = p.programas.first(where: { $0.pid == pid }),
                  programa.ids.isEmpty, let actual = entorno.identidad(pid),
                  actual.pid == pid, actual.uid == getuid(), actual.segundos > 0,
                  actual.ruta == programa.ruta, actual.trabajo == raiz else { return nil }
            if esBun(actual.ruta) {
                let usaPaquetes = ["/node_modules", "/native/target"].contains {
                    p.abiertos.procesos(dentroDe: raiz + $0, terminales: false).contains(pid)
                }
                guard bun == nil, usaPaquetes else { return nil }
                bun = actual
            } else if actual.ruta == "/usr/bin/head" {
                lector = actual
            } else { return nil }
        }
        guard let bun else { return nil }
        return [lector, bun].compactMap { $0 }
    }

    private static func elegible(_ el: Elemento) -> Bool {
        el.riesgo == .seguro && el.marcable && !el.desmarcadoAMano && el.accion == .borrar
            && !el.enPapeleraMaximo && el.nivel <= .maximo && el.soloAvisosDeUso
            && !el.requiereReposoMaximo && !el.avisos.contains { $0.icono == Evaluador.iconoReciente }
            && !el.rutas.isEmpty
    }

    private static func cacheDeBun(_ el: Elemento) -> Bool {
        guard el.rutas.count == 1 else { return false }
        if el.verificacionBun != nil { return true }
        guard el.categoria == .cachesApps, el.rutaPrincipal.path == Rutas.enHome("Library/Caches/bun").path,
              case .app(let nombre, let claves) = el.enUso else { return false }
        return nombre.lowercased() == "bun" && Set(claves.map { $0.lowercased() }) == ["bun"]
    }

    static func bloqueos(_ elementos: [Elemento], _ p: Procesos) -> [BloqueoProyecto] {
        guard p.abiertos.leidos else { return [] }
        return bloqueos(elementos, p, entorno: sistema)
    }

    static func bloqueos(_ elementos: [Elemento], _ p: Procesos, entorno: Entorno) -> [BloqueoProyecto] {
        guard p.fiable else { return [] }
        var grupos = [String: [Elemento]](), caches = [Elemento]()
        for el in elementos where elegible(el) && p.quienUsa(el) != nil {
            if el.categoria == .proyectos, case .proyecto(_, let raiz) = el.enUso,
               el.rutas.allSatisfy({ $0.path.hasPrefix(raiz + "/") }) {
                grupos[raiz, default: []].append(el)
            } else if cacheDeBun(el) {
                caches.append(el)
            }
        }
        guard !grupos.isEmpty else { return [] }
        let android = entorno.android(p)
        return grupos.keys.sorted().compactMap { raiz in
            guard var lista = grupos[raiz], !Evaluador.pareceRespaldo(raiz),
                  Rutas.real(URL(fileURLWithPath: raiz)) == raiz,
                  let estado = Compresor.EstadoArchivo(ruta: raiz), estado.dueno == getuid(),
                  estado.modo & S_IFMT == S_IFDIR, estado.modo & 0o002 == 0,
                  Escaner.bloqueoNode(raiz + "/node_modules", raiz: raiz),
                  ["bun.lock", "bun.lockb"].contains(where: { Rutas.existe(raiz + "/" + $0) }),
                  let ids = identificados(raiz, p, entorno, android: android) else { return nil }
            let pids = Set(ids.map(\.pid))
            // Una terminal situada en la raíz no bloquea el proyecto. Si está
            // dentro de lo que se quiere retirar, sí protege esa carpeta.
            lista.removeAll { el in
                el.rutas.contains { !p.abiertos.procesos(dentroDe: $0.path).isSubset(of: pids) }
            }
            guard !lista.isEmpty else { return nil }
            let otrosBun = p.programas.contains {
                !pids.contains($0.pid) && ["bun", "bunx", "bun-debug"].contains(Rutas.nombre($0.ruta).lowercased())
            }
            if !otrosBun {
                lista += caches.filter { cache in
                    let ruta = cache.rutaPrincipal.path
                    return (ruta == Rutas.enHome(".bun/install/cache").path || CacheBun.raizLocal(ruta) == raiz
                            || ruta == Rutas.enHome("Library/Caches/bun").path)
                        && p.abiertos.procesos(dentroDe: ruta).isSubset(of: pids)
                }
            }
            var rutas = [UUID: [String]]()
            for el in lista { rutas[el.id] = el.rutas.map(\.path) }
            return BloqueoProyecto(nombre: Rutas.nombre(raiz), raiz: raiz,
                elementos: rutas.keys.sorted { $0.uuidString < $1.uuidString }, procesos: ids,
                dispositivo: estado.dispositivo, inodo: estado.inodo, rutas: rutas)
        }
    }

    /// Solo para una selección ya confirmada. La lista de procesos se vuelve
    /// a resolver antes de cada petición. Nunca se envía una señal a un grupo.
    static func detener(_ bloqueo: BloqueoProyecto, elementos: [Elemento], cancelado: () -> Bool) -> Resultado {
        detener(bloqueo, elementos: elementos, cancelado: cancelado, entorno: sistema)
    }

    static func detener(_ bloqueo: BloqueoProyecto, elementos: [Elemento], cancelado: () -> Bool,
                        entorno: Entorno) -> Resultado {
        func omitir(_ motivo: String) -> Resultado { ([], "\(bloqueo.nombre) · \(motivo)", false) }
        let autorizados = Set(bloqueo.elementos)
        let lista = elementos.filter { autorizados.contains($0.id) }
        guard !cancelado(), !bloqueo.procesos.isEmpty, !lista.isEmpty, lista.count == autorizados.count,
              Set(lista.map(\.id)) == autorizados,
              lista.allSatisfy({ elegible($0) && bloqueo.rutas[$0.id] == $0.rutas.map(\.path)
                  && Escaner.conservaRequisitosProyecto($0) })
        else { return omitir("La selección cambió o se canceló.") }
        var solicitados = Set<pid_t>()
        for esperado in bloqueo.procesos {
            guard !cancelado() else { return omitir("Cierre cancelado.") }
            let captura = entorno.capturar()
            // Una tubería puede cerrarse por completo al terminar su lector.
            // No enviar una segunda señal si ambos procesos ya han salido.
            if captura.fiable && bloqueo.procesos.allSatisfy({ entorno.salio($0.pid) }) { break }
            guard let actual = bloqueos(lista, captura, entorno: entorno).first(where: { $0.raiz == bloqueo.raiz }),
                  actual.dispositivo == bloqueo.dispositivo, actual.inodo == bloqueo.inodo,
                  Set(actual.elementos) == autorizados,
                  actual.procesos.allSatisfy(bloqueo.procesos.contains),
                  bloqueo.procesos.allSatisfy({ solicitados.contains($0.pid) || actual.procesos.contains($0) }),
                  !cancelado(), entorno.identidad(esperado.pid) == esperado
            else { return omitir("Cambió la actividad del proyecto. Vuelve a comprobarlo.") }
            guard entorno.solicitar(esperado.pid) else { return omitir("El proceso no aceptó el cierre.") }
            solicitados.insert(esperado.pid)
        }
        for _ in 0..<48 {
            if cancelado() { return omitir("Cierre cancelado.") }
            if solicitados.allSatisfy(entorno.salio) { break }
            entorno.esperar()
        }
        guard !cancelado(), solicitados.allSatisfy(entorno.salio) else {
            return omitir("Algún proceso sigue en marcha o el cierre se canceló.")
        }
        let final = entorno.capturar()
        guard final.fiable, !cancelado(), let raiz = Compresor.EstadoArchivo(ruta: bloqueo.raiz),
              raiz.dispositivo == bloqueo.dispositivo, raiz.inodo == bloqueo.inodo,
              final.quienUsa(.proyecto(nombre: bloqueo.nombre, raiz: bloqueo.raiz)) == nil
        else { return omitir("Sigue en uso o no se pudo comprobar el proyecto.") }
        let libres = lista.compactMap { original -> Elemento? in
            var el = original
            el.comprobarUso(final)
            guard !el.abiertoAhora, el.avisos.isEmpty, final.quienUsa(el) == nil,
                  Escaner.conservaRequisitosProyecto(el), CacheBun.permite(el, maximo: true, procesos: final)
            else { return nil }
            return el
        }
        guard !cancelado(), !libres.isEmpty else { return omitir("No quedaron elementos disponibles.") }
        return (libres, "\(bloqueo.nombre) · \(libres.count) elementos disponibles tras el cierre.", true)
    }
}
