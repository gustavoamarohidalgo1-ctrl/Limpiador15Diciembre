import Foundation

/// La hoja y el diagnóstico usan el mismo lote ya filtrado. La meta, las
/// peticiones de purga, el intercambio y los envíos a la Papelera no lo amplían.
struct LimpiezaLocal {
    let acciones: [DatosDelSistema.AccionSistema]
    let partes: [String]
    let servicios: [DatosDelSistema.Resto]
    let optimizacion: OptimizadorAppsRoot.Resumen?
    let sistemaDisponible: Int64
    let usuario: Int64
    let sistema: Int64
    let compresion: Int64
    let ahorro: Int64
    let libre: Int64
    /// Incluye el lote inmediato. Lo pendiente solo podrá entrar tras revalidarlo.
    let potencial: Int64
    var pendiente: Int64 { potencial - ahorro }

    init(disco: InfoDisco, lote: LoteMaximo, visibles: [Elemento], informe: DatosDelSistema.Informe?,
         limpiarSistema: Bool = true, optimizar: Bool = true, comprimir: Bool = true,
         saltadas: Set<String> = [], adicional: MedicionAdicional? = nil) {
        let term = informe?.limpiezaTerminal
        let extras = (informe?.accionesRootExtras ?? []).filter { (adicional?.bytes($0) ?? 0) > 0 }
        let principales = term?.acciones ?? []
        var vistas = Set<DatosDelSistema.AccionSistema>()
        acciones = (principales + extras).filter { vistas.insert($0).inserted }
        partes = (term?.partes ?? []) + extras.map { "\($0.titulo) (\(Formato.bytes(adicional?.bytes($0) ?? 0)))" }
        // El análisis de usuario cubre otras raíces. Ante un solapamiento se
        // omite la estimación del grupo entero, nunca se prorratea una carpeta.
        let ocupadas = ReservasMaximo(raices: (lote.inmediatos + visibles.filter(\.desmarcadoAMano))
            .flatMap { $0.rutas.map(\.path) } + Array(lote.aPapelera))
        let solapa = principales.flatMap(Self.raices).contains(where: ocupadas.afecta)
        servicios = (informe?.serviciosHuerfanos ?? []).filter {
            !ocupadas.afecta($0.id) && OptimizadorAppsRoot.identidadAprobada($0.id) != nil
        }
        let bytesServicios = servicios.reduce(Int64(0)) { $0 + max(0, $1.bytes ?? 0) }
        let extraMedido = extras.reduce(Int64(0)) { suma, accion in
            guard !Self.raices(accion).contains(where: ocupadas.afecta) else { return suma }
            let medido = adicional?.bytes(accion) ?? 0
            return suma + min(medido, max(0, disco.usado - suma))
        }
        sistemaDisponible = (solapa ? 0 : max(0, term?.bytes ?? 0)) + bytesServicios + extraMedido
        sistema = limpiarSistema ? sistemaDisponible : 0

        // No se puede atribuir la estimación conjunta de una suite a un subconjunto.
        let retiraCLT = limpiarSistema && (principales.contains(.commandLineTools) || principales.contains(.sdkAnteriorCLT))
        let clt = !retiraCLT && !ocupadas.afecta("/Library/Developer/CommandLineTools")
        if comprimir, let base = informe?.optAppsRoot {
            let apps = base.apps.filter {
                !$0.abierta && !saltadas.contains($0.bundleID.lowercased()) && !ocupadas.afecta($0.ruta)
                    && OptimizadorAppsRoot.identidadAprobada($0.ruta) != nil
            }
            let todas = !apps.isEmpty && apps.count == base.apps.count
            optimizacion = apps.isEmpty && (!clt || base.ahorroCLT <= 0) ? nil :
                .init(apps: apps, ahorroClonacion: todas ? base.ahorroClonacion : 0,
                      archivosClonables: todas ? base.archivosClonables : 0,
                      ahorroCompresion: todas ? base.ahorroCompresion : 0,
                      archivosComprimibles: todas ? base.archivosComprimibles : 0,
                      ahorroCLT: clt ? base.ahorroCLT : 0, archivosCLT: clt ? base.archivosCLT : 0)
        } else {
            optimizacion = nil
        }
        compresion = optimizar ? max(0, optimizacion?.ahorroTotal ?? 0) : 0
        usuario = max(0, lote.bytesInmediatos)
        let tope = disco.total > 0 ? disco.usado : 0
        ahorro = [usuario, sistema, compresion].reduce(Int64(0)) { $0 + min($1, tope - $0) }
        libre = disco.libre + ahorro

        // Las opciones administrativas también pueden coincidir con algo en espera.
        // Sus importes se estimaron por grupo, así que no se prorratean a ciegas.
        let reservadas = lote.rutasEnEspera
        let ocupaSistema = acciones.flatMap(Self.raices).contains(where: reservadas.afecta)
            || servicios.contains { reservadas.afecta($0.id) }
        let ocupaApps = optimizacion?.apps.contains { reservadas.afecta($0.ruta) } ?? false
        let ocupaCLT = reservadas.afecta("/Library/Developer/CommandLineTools")
        let cltActual = optimizar ? (optimizacion?.ahorroCLT ?? 0) : 0
        let contribuciones = [lote.potencialUsuario, ocupaSistema ? 0 : sistema,
                              ocupaApps ? 0 : max(0, compresion - cltActual),
                              ocupaCLT ? 0 : cltActual]
        let conjunto = contribuciones.reduce(Int64(0)) { $0 + min(max(0, $1), tope - $0) }
        potencial = max(ahorro, conjunto)
    }

    private static func raices(_ accion: DatosDelSistema.AccionSistema) -> [String] {
        switch accion {
        case .registros: return ["/private/var/db/diagnostics", "/private/var/db/uuidtext"]
        case .commandLineTools, .sdkAnteriorCLT: return ["/Library/Developer/CommandLineTools"]
        case .restosXcodeSistema: return ["/Library/Developer/PrivateFrameworks", "/Library/Developer/DeviceKit",
                                         "/Library/Developer/CoreSimulator", "/Library/Preferences/com.apple.dt.Xcode.plist"]
        case .imagenesDDI: return ["/Library/Developer/DeveloperDiskImages", "/Library/Developer/CoreDevice/CandidateDDIs"]
        case .capturasWiFi: return ["/Library/Logs/CrashReporter/CoreCapture/WiFi"]
        case .simbolosSistema: return [MedicionAdicional.simbolos]
        case .colaDeBorrado: return [MedicionAdicional.cola]
        default: return []
        }
    }

    /// Centésimas decimales completas. Una estimación inferior nunca se
    /// presenta como si ya hubiera alcanzado el siguiente umbral.
    static func gb(_ bytes: Int64) -> String {
        let centesimas = max(0, bytes) / 10_000_000
        let fraccion = centesimas % 100
        return "\(centesimas / 100).\(fraccion < 10 ? "0" : "")\(fraccion) GB"
    }

    /// Solo las operaciones ofrecidas en esta sesión. La previsión de espacio
    /// libre usa exactamente los mismos bytes, sin redondear al siguiente GB.
    var tituloSesion: String {
        let cantidad = ahorro > 0 && ahorro < 10_000_000 ? Formato.bytes(ahorro) : Self.gb(ahorro)
        return "Esta sesión · \(cantidad) estimados"
    }

    var titulo: String { "Limpieza local · +\(Self.gb(ahorro))" }
}
