import Darwin
import Foundation

/// La hoja puede autorizar una vez el cierre normal de una app con tareas activas.
/// La autorización identifica las instancias mostradas, no futuras aperturas de la app.
struct PermisoCierreSesion: Hashable, Sendable {
    let bloqueo: BloqueoDeApp
    private let instancias: [pid_t: Identidad]

    struct Identidad: Hashable, Sendable {
        let propietario: uid_t
        let segundos: UInt64
        let microsegundos: UInt64
        let ejecutable: String

        static func leer(_ pid: pid_t) -> Self? {
            var info = proc_bsdinfo()
            let tam = Int32(MemoryLayout<proc_bsdinfo>.size)
            var ruta = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard pid > 1, pid != getpid(),
                  proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, tam) == tam,
                  info.pbi_pid == UInt32(pid), info.pbi_uid == info.pbi_ruid,
                  proc_pidpath(pid, &ruta, UInt32(ruta.count)) > 0 else { return nil }
            return Self(propietario: info.pbi_uid, segundos: info.pbi_start_tvsec,
                        microsegundos: info.pbi_start_tvusec, ejecutable: String(cString: ruta))
        }
    }

    /// Se aplica la misma excepción de antigüedad que en CierreDeApps.estadoCierres.
    /// Ser candidato no autoriza ningún cierre ni modifica los bloqueos automáticos.
    static func candidatos(_ elementos: [Elemento], _ procesos: Procesos,
                           raicesAndroid: [String]? = nil,
                           identidad: (pid_t) -> Identidad? = Identidad.leer) -> [Self] {
        guard procesos.fiable else { return [] }
        let aptos = elementos.filter {
            !$0.usadoPorServicio && (!$0.esperaQuieto || ($0.categoria == .cachesApps && $0.riesgo == .seguro))
        }
        let bloqueos = CierreDeApps.bloqueos(aptos, procesos)
        guard !bloqueos.isEmpty else { return [] }
        let raices = raicesAndroid ?? Rutas.tuyoEnTmp().filter(SesionAndroidTemporal.reservada)
        let proteccion = ProteccionAgentes(procesos, raicesAndroid: raices)
        let android = TrabajoAndroid(procesos, raices: raices)
        return bloqueos.compactMap { bloqueo in
            guard proteccion.impideCerrar(bloqueo.bundleID),
                  let instancias = capturar(bloqueo, procesos, android, identidad) else { return nil }
            return Self(bloqueo: bloqueo, instancias: instancias)
        }
    }

    /// La tarea puede haber terminado. La app debe seguir siendo exactamente la
    /// que se mostró, tanto en la captura nueva como en NSWorkspace y en el kernel.
    func vigente(_ id: String, procesos: Procesos, actuales: Set<pid_t>,
                 raicesAndroid: [String]? = nil,
                 identidad: (pid_t) -> Identidad? = Identidad.leer) -> Bool {
        guard procesos.fiable, id.lowercased() == bloqueo.bundleID,
              actuales == Set(instancias.keys) else { return false }
        let android = TrabajoAndroid(procesos, raices: raicesAndroid)
        return Self.capturar(bloqueo, procesos, android, identidad) == instancias
    }

    private static func capturar(_ bloqueo: BloqueoDeApp, _ procesos: Procesos, _ android: TrabajoAndroid,
                                 _ identidad: (pid_t) -> Identidad?) -> [pid_t: Identidad]? {
        let id = bloqueo.bundleID.lowercased()
        guard !id.isEmpty, !CierreDeApps.nunca.contains(id), id != Bundle.main.bundleIdentifier?.lowercased(),
              !android.apps.contains(id), !id.hasPrefix("com.google.android.studio"),
              let app = bloqueo.url?.standardizedFileURL, app.isFileURL, app.pathExtension.lowercased() == "app",
              !id.hasPrefix("com.apple."), !app.path.hasPrefix("/System/"),
              app.path != Bundle.main.bundleURL.standardizedFileURL.path,
              procesos.actualizadorEnMarcha(id: id, ruta: app.path) == nil else { return nil }
        var resultado = [pid_t: Identidad]()
        for ventana in procesos.apps where ventana.normal && ventana.bundleID.lowercased() == id {
            let pid = ventana.pid
            guard pid > 1, pid != getpid(), resultado[pid] == nil,
                  ventana.url?.standardizedFileURL.path == app.path,
                  !procesos.editoresSinLeer.contains(ventana.nombre),
                  let info = identidad(pid), info.propietario == getuid(), info.segundos > 0,
                  info.ejecutable.hasPrefix(app.path + "/Contents/MacOS/") else { return nil }
            resultado[pid] = info
        }
        return resultado.isEmpty ? nil : resultado
    }
}
