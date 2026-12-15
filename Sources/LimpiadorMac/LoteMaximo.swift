import Foundation

/// Todo lo que va a la Papelera sigue ocupando espacio, incluso cuando lo mueve un comando.
extension Elemento {
    var planBun: OptimizacionBun.Plan? {
        if case .comprimir(let compresion) = accion { return compresion.bun }
        return nil
    }

    /// El mismo criterio se aplica a elementos directos y a los que esperan al cierre de una app.
    func retiraPaquetesBun(_ raices: Set<String>) -> Bool {
        guard !raices.isEmpty, accion == .borrar || enPapeleraMaximo else { return false }
        return rutas.contains { u in
            let p = u.path.precomposedStringWithCanonicalMapping.lowercased()
            return raices.contains(p) || Totales.dentroDe(p, raices) || raices.contains { $0.hasPrefix(p + "/") }
        }
    }

    /// Ningún borrado de Máximo, tampoco de un contenedor padre o una
    /// selección antigua, debe forzar la reinstalación del entorno activo.
    var retiraEntornoPrincipal: Bool {
        guard accion == .borrar || enPapeleraMaximo else { return false }
        let activo = Rutas.enHome(".cache/codex-runtimes/codex-primary-runtime").standardizedFileURL.path.lowercased()
        return rutas.contains {
            let ruta = $0.standardizedFileURL.path.lowercased()
            return ruta == activo || ruta.hasPrefix(activo + "/") || activo.hasPrefix(ruta + "/")
        }
    }

    var enPapeleraMaximo: Bool {
        if case .comando(let binario, _, _, _) = accion { return binario == "/usr/bin/trash" }
        return accion == .borrar && (!marcable || vaSiempreALaPapelera)
    }
}

/// Índice de exclusiones. Una decisión sobre una carpeta también limita las otras reglas
/// que propongan esa misma carpeta, sus hijos o su contenedor.
struct ReservasMaximo {
    private var rutas = Set<String>()
    private var padres = Set<String>()

    init(raices: [String]) {
        for raiz in raices { reservar(raiz) }
    }

    init(_ todos: [Elemento], soloExplicitas: Bool = false) {
        for el in todos {
            if (el.accion == .borrar || el.enPapeleraMaximo) && (el.desmarcadoAMano || (!soloExplicitas && el.riesgo != .seguro)) {
                for u in el.rutas { reservar(u.path) }
            }
            for copia in el.copiasExigidas { reservar(copia.ruta) }
        }
    }

    private static func normalizada(_ ruta: String) -> String {
        let clave = ruta.precomposedStringWithCanonicalMapping.lowercased()
        return ["/var", "/tmp", "/etc"].contains(where: { clave == $0 || clave.hasPrefix($0 + "/") })
            ? "/private" + clave : clave
    }

    private mutating func reservar(_ ruta: String) {
        let clave = Self.normalizada(ruta)
        guard rutas.insert(clave).inserted else { return }
        var actual = clave[...]
        while let i = actual.lastIndex(of: "/"), i > actual.startIndex {
            actual = actual[..<i]
            if !padres.insert(String(actual)).inserted { break }
        }
    }

    func conflicto(_ el: Elemento) -> Bool {
        guard el.accion == .borrar || el.enPapeleraMaximo else { return false }
        return !rutas.isEmpty && el.rutas.contains { afecta($0.path) }
    }

    func afecta(_ ruta: String) -> Bool {
        let clave = Self.normalizada(ruta)
        return rutas.contains(clave) || padres.contains(clave) || Totales.dentroDe(clave, rutas)
    }

    /// El archivo sustituye el árbol completo. Sus orígenes y copias tampoco pueden
    /// servir para justificar otra operación de la misma ejecución.
    func interfiereConArchivo(_ el: Elemento) -> Bool {
        guard !rutas.isEmpty else { return false }
        if el.rutas.contains(where: { afecta($0.path) }) || el.copiasExigidas.contains(where: { afecta($0.ruta) }) {
            return true
        }
        switch el.accion {
        case .comprimir(let c): return c.raices.contains(where: afecta)
        case .clonar(let grupo):
            func toca(_ g: Clonacion) -> Bool {
                afecta(g.original.ruta) || g.copias.contains { afecta($0.ruta) } || g.otros.contains(where: toca)
            }
            return toca(grupo)
        default: return false
        }
    }
}

/// Lote inmutable de Máximo. La vista, el cierre de procesos, el diagnóstico y el ejecutor
/// reciben los mismos identificadores. El estado cambiante solo puede reducir el lote.
struct LoteMaximo {
    static let claveMeta = "guardianMetaGB"
    static func metaGB(_ preferencias: UserDefaults = .standard) -> Int {
        let gb = preferencias.integer(forKey: claveMeta)
        return gb >= 20 ? min(1000, gb) : 200
    }
    static var objetivo: Int64 { Int64(metaGB()) * 1_000_000_000 }
    // Una sola lectura por máquina. Sin historial de rutas ni tareas en segundo plano.
    static let claveUltimoLibre = "maximo.ultimoLibreMedido"

    static func cambioDesdeAnterior(actual: Int64, preferencias: UserDefaults = .standard) -> Int64? {
        guard actual > 0, let anterior = preferencias.object(forKey: claveUltimoLibre) as? NSNumber,
              anterior.int64Value > 0 else { return nil }
        return actual - anterior.int64Value
    }

    let usuario: [Elemento]
    let inmediatos: [Elemento]
    let aPapelera: Set<String>
    let apps: [BloqueoDeApp]
    let gradle: BloqueoDeGradle?
    let sesion: CierresDeSesion
    let bytesApps: Int64
    let bytesInmediatos: Int64
    /// Importes para visualizar el alcance. El ejecutor solo recibe el lote confirmado.
    let potencialUsuario: Int64
    let rutasEnEspera: ReservasMaximo
    let requiereNuevoAnalisis: Bool
    let bytesAPFS: Int64
    let bytesPapelera: Int64
    let excluidos: Set<UUID>
    let omitidosPorMeta: Set<UUID>
    var reservados: Int { excluidos.count - omitidosPorMeta.count }

    /// Solo retira decisiones ya autorizadas. Cada alternativa pasa por las mismas
    /// reglas APFS y de solapamiento que el lote final. Si la meta está lejos no se
    /// altera el perfil, sus exclusiones ni la selección manual del usuario.
    static func innecesarios(_ permitidos: [Elemento], deficit: Int64?, indice: Indice?,
                            plan: PlanMaximo, cierres: Set<UUID>) -> Set<UUID> {
        guard let deficit else { return [] }
        if deficit <= 0 { return Set(permitidos.map(\.id)) }
        let elegibles = permitidos.filter { !$0.enPapeleraMaximo && $0.riesgo == .seguro }
        func cubre(_ seleccion: [Elemento]) -> Bool {
            Totales.sumaSinRepetir(seleccion) + (indice?.adicionalAPFS(seleccion) ?? 0) >= deficit
        }
        guard cubre(elegibles) else { return [] }
        let baratos = Set(plan.regenera.map(\.id))
        let ahorro = Set(plan.sinBorrar.map(\.id))
        func prioridad(_ el: Elemento) -> Int {
            if cierres.contains(el.id) { return 3 }
            if baratos.contains(el.id) { return 0 }
            if ahorro.contains(el.id) { return 1 }
            return 2
        }
        let orden = elegibles.sorted {
            let a = prioridad($0), b = prioridad($1)
            if a != b { return a < b }
            if $0.bytesLiberables != $1.bytesLiberables { return $0.bytesLiberables > $1.bytesLiberables }
            return $0.rutaPrincipal.path < $1.rutaPrincipal.path
        }
        // Buscar el primer prefijo suficiente, sin separar parejas APFS.
        var bajo = 1, alto = orden.count
        while bajo < alto {
            let i = (bajo + alto) / 2
            if cubre(Array(orden.prefix(i))) { alto = i } else { bajo = i + 1 }
        }
        var seleccion = Array(orden.prefix(alto))
        // Poda acotada para no bloquear la interfaz con miles de archivos.
        if seleccion.count <= 40 {
            for i in seleccion.indices.reversed() {
                var resto = seleccion
                resto.remove(at: i)
                if cubre(resto) { seleccion = resto }
            }
        }
        let invalidos = sinBeneficio(seleccion, indice)
        seleccion.removeAll { invalidos.contains($0.id) }
        guard cubre(seleccion) else { return [] }
        return Set(permitidos.map(\.id)).subtracting(seleccion.map(\.id))
    }

    static func sinBeneficio(_ lote: [Elemento], _ indice: Indice?) -> Set<UUID> {
        func sinPareja(_ lista: [Elemento]) -> Set<UUID> {
            indice?.sinAhorroConjuntoAPFS(lista) ?? Set(lista.filter(\.soloEnConjuntoAPFS).map(\.id))
        }
        var fuera = sinPareja(lote)
        // Si se va a vaciar la distribución de Electron, nunca sumar ni ejecutar
        // la compresión del mismo paquete. Al conservarla sí se puede comprimir.
        let electron = Set(lote.filter {
            !fuera.contains($0.id) && $0.accion == .borrar && CacheElectronAPFS.esCache($0)
        }.map { $0.rutaPrincipal.path + "/dist/Electron.app" })
        for el in lote {
            if case .comprimir(let c) = el.accion, let programa = c.programaMaximo,
               programa.esElectron, electron.contains(programa.raiz) { fuera.insert(el.id) }
        }
        // La compresión de Bun necesita todas las referencias. Comparamos su ahorro
        // con el que realmente aporta retirar paquetes, incluidos los clones de APFS.
        for el in lote where el.planBun != nil {
            guard let plan = el.planBun else { continue }
            let raices = Set(plan.raices.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
            let otros = lote.filter { $0.id != el.id && !fuera.contains($0.id) }
            let retiros = otros.filter { $0.retiraPaquetesBun(raices) }
            guard !retiros.isEmpty else { continue }
            if retiros.contains(where: { $0.enPapeleraMaximo || $0.seleccionado || CacheBun.reconoce($0) }) {
                fuera.insert(el.id)
                continue
            }
            let ids = Set(retiros.map(\.id))
            let restantes = otros.filter { !ids.contains($0.id) }
            let sinClon = sinPareja(restantes)
            let conservar = restantes.filter { !sinClon.contains($0.id) }
            func ganancia(_ lista: [Elemento]) -> Int64 {
                let ahora = lista.filter { !$0.enPapeleraMaximo }
                return Totales.sumaSinRepetir(ahora) + (indice?.adicionalAPFS(ahora) ?? 0)
            }
            if ganancia(conservar) + el.bytesLiberables >= ganancia(otros) {
                fuera.formUnion(ids)
                fuera.formUnion(sinClon)
            } else {
                fuera.insert(el.id)
            }
        }
        return fuera
    }

    init(plan: PlanMaximo, visibles: [Elemento], indice: Indice?, bloqueos: [BloqueoDeApp],
         bloqueoGradle: BloqueoDeGradle?, saltadas: Set<String> = [],
         propuesta: CierresDeSesion = .init(), proyectosSaltados: Set<String> = [],
         cerrarApps: Bool = true, detenerGradle: Bool = true, comprimir: Bool = true,
         coste: Bool = true, manual: Bool = true, incluirOptIn: Bool = false, agresivos: Bool = false,
         conservarBun: Bool = false, resultados: Set<UUID> = [],
         conservarInstalaciones: Bool = false, archivar: [String] = [], deficit: Int64? = nil) {
        let reservas = ReservasMaximo(visibles)
        let explicitas = ReservasMaximo(visibles, soloExplicitas: true)
        let archivo = ReservasMaximo(raices: archivar)
        let copiasSIGA = ReservasMaximo(raices: (indice?.copiasSIGA ?? []).flatMap { [$0.archivo.path, $0.guia.path] })
        let modulos = ReservasMaximo(raices: conservarInstalaciones
            ? (indice?.artefactos.filter { $0.tipo == .node }.map(\.ruta) ?? []) : [])
        let niveles: Set<NivelMarcado> = coste ? [.normal, .maximo] : [.normal]
        let todasLasApps = bloqueos + propuesta.activas.map(\.bloqueo)
        let omitidos = Set(todasLasApps.filter { saltadas.contains($0.id) }.flatMap(\.elementos))
        let porID = Dictionary(uniqueKeysWithValues: visibles.map { ($0.id, $0) })
        let retenidas = conservarBun
            ? Set(visibles.compactMap(\.planBun).flatMap(\.raices).map { $0.precomposedStringWithCanonicalMapping.lowercased() })
            : []
        var protegidos = Set<UUID>()

        func admite(_ el: Elemento, registrar: Bool) -> Bool {
            if archivo.interfiereConArchivo(el) || copiasSIGA.conflicto(el)
                || (conservarInstalaciones && (el.retiraDependenciasNode || modulos.conflicto(el))) {
                if registrar { protegidos.insert(el.id) }
                return false
            }
            if el.retiraPaquetesBun(retenidas) {
                if registrar { protegidos.insert(el.id) }
                return false
            }
            if el.retiraEntornoPrincipal {
                if registrar { protegidos.insert(el.id) }
                return false
            }
            guard !el.desmarcadoAMano, !omitidos.contains(el.id) else { return false }
            if !comprimir && (el.accion.comprime || el.accion.une || el.accion.compactaGit || el.accion.compactaBase) {
                return false
            }
            if (el.riesgo == .seguro ? reservas : explicitas).conflicto(el) {
                if registrar { protegidos.insert(el.id) }
                return false
            }
            return true
        }
        func permitido(_ el: Elemento) -> Bool { admite(el, registrar: true) }
        func alCerrar(_ ids: [UUID]) -> [Elemento] {
            ids.compactMap { porID[$0] }.filter {
                $0.marcable && $0.riesgo == .seguro && niveles.contains($0.nivel)
                    && $0.soloAvisosDeUso && permitido($0)
            }
        }
        let elegidos = plan.nunca.filter { resultados.contains($0.id) && ArchivosMaximo.opcional($0) }
        let directos = (plan.aLimpiar(sinBorrar: comprimir, cuesta: coste, aMano: manual,
                                    incluirOptIn: incluirOptIn, incluirAgresivos: agresivos) + elegidos).filter(permitido)
        var deApps: [Elemento] = []
        let candidatas: [BloqueoDeApp] = todasLasApps.compactMap { b in
            guard !saltadas.contains(b.id), !CierreDeApps.nunca.contains(b.bundleID.lowercased()),
                  b.bundleID.lowercased() != Bundle.main.bundleIdentifier?.lowercased() else { return nil }
            let lista = alCerrar(b.elementos)
            guard !lista.isEmpty else { return nil }
            deApps += lista
            return BloqueoDeApp(bundleID: b.bundleID, nombre: b.nombre, url: b.url,
                                elementos: lista.map(\.id), aviso: b.aviso)
        }
        let deGradle = bloqueoGradle.flatMap { $0.compilando ? nil : alCerrar($0.elementos) } ?? []
        var deProyectos: [Elemento] = []
        let candidatos = propuesta.proyectos.compactMap { bloqueo -> BloqueoProyecto? in
            guard !proyectosSaltados.contains(bloqueo.raiz) else { return nil }
            let lista = alCerrar(bloqueo.elementos).filter {
                !$0.enPapeleraMaximo && !$0.esperaQuieto && !$0.requiereReposoMaximo && $0.abiertoAhora
            }
            guard lista.contains(where: { $0.categoria == .proyectos }) else { return nil }
            deProyectos += lista
            var copia = bloqueo
            copia.elementos = lista.map(\.id)
            return copia
        }
        var vistos = Set<UUID>()
        let provisional = (directos + (cerrarApps ? deApps : []) + (detenerGradle ? deGradle : []) + deProyectos)
            .filter { vistos.insert($0.id).inserted }
        var sinBeneficio = Self.sinBeneficio(provisional, indice)
        omitidosPorMeta = Self.innecesarios(provisional.filter { !sinBeneficio.contains($0.id) }, deficit: deficit,
            indice: indice, plan: plan, cierres: Set((deApps + deGradle + deProyectos).map(\.id)))
        sinBeneficio.formUnion(omitidosPorMeta)
        // Una caché global no justifica por sí sola detener un proyecto si la
        // meta o las exclusiones ya retiraron todas sus acciones locales.
        for grupo in candidatos where !grupo.elementos.contains(where: {
            !sinBeneficio.contains($0) && porID[$0]?.categoria == .proyectos
        }) {
            sinBeneficio.formUnion(grupo.elementos)
        }
        protegidos.formUnion(sinBeneficio)
        usuario = directos.filter { !sinBeneficio.contains($0.id) }
        apps = candidatas.compactMap { b in
            let ids = b.elementos.filter { !sinBeneficio.contains($0) }
            guard !ids.isEmpty else { return nil }
            return BloqueoDeApp(bundleID: b.bundleID, nombre: b.nombre, url: b.url,
                                elementos: ids, aviso: b.aviso)
        }
        let idsApps = Set(apps.map(\.id))
        let especiales = propuesta.activas.filter { cerrarApps && idsApps.contains($0.bloqueo.id) }
        let proyectos = candidatos.compactMap { bloqueo -> BloqueoProyecto? in
            var copia = bloqueo
            copia.elementos.removeAll { sinBeneficio.contains($0) }
            return copia.elementos.isEmpty ? nil : copia
        }
        sesion = CierresDeSesion(activas: especiales, proyectos: proyectos)
        bytesApps = Totales.sumaSinRepetir(deApps.filter { !sinBeneficio.contains($0.id) })
        let gradleUtil = deGradle.filter { !sinBeneficio.contains($0.id) }
        if let b = bloqueoGradle, !gradleUtil.isEmpty {
            gradle = BloqueoDeGradle(versiones: b.versiones, pids: b.pids, compilando: false,
                elementos: gradleUtil.map(\.id), bytes: Totales.sumaSinRepetir(gradleUtil))
        } else {
            gradle = nil
        }
        let conjunto = provisional.filter { !sinBeneficio.contains($0.id) }
        let ahora = conjunto.filter { !$0.enPapeleraMaximo }
        let papelera = conjunto.filter(\.enPapeleraMaximo)
        let rutasPapelera = Set(papelera.flatMap { $0.rutas.map(\.path) })
        inmediatos = ahora
        aPapelera = rutasPapelera
        bytesPapelera = Totales.sumaSinRepetir(papelera, liberable: false)
        bytesAPFS = indice?.adicionalAPFS(ahora) ?? 0
        bytesInmediatos = Totales.sumaSinRepetir(ahora, aPapelera: rutasPapelera) + bytesAPFS
        excluidos = protegidos

        // Un único inventario para ambas cifras. Un cierre previsto ya forma parte
        // de "ahora". No incrementar su ahorro si también aparece como bloqueado.
        let porMeta = omitidosPorMeta
        let presentes = Set(conjunto.map(\.id))
        let papeleraActual = ReservasMaximo(raices: Array(rutasPapelera))
        let espera = visibles.filter { el in
            guard !presentes.contains(el.id), el.riesgo == .seguro,
                  !el.vaSiempreALaPapelera, el.accion != .vaciarPapelera,
                  el.soloAvisosDeUso, niveles.contains(el.nivel),
                  !papeleraActual.interfiereConArchivo(el), admite(el, registrar: false)
            else { return false }
            if el.requiereReposoMaximo && el.categoria == .sistema && el.accion == .borrar {
                return coste
            }
            return el.marcable && !el.enPapeleraMaximo &&
                (el.abiertoAhora || !el.avisos.isEmpty || porMeta.contains(el.id))
        }
        if espera.isEmpty {
            potencialUsuario = bytesInmediatos
            rutasEnEspera = ReservasMaximo(raices: [])
            requiereNuevoAnalisis = false
        } else {
            // Volver a sumar la unión, incluidos los clones. La compresión de una
            // carpeta pendiente de retirada no vuelve a ahorrar sus mismos bloques.
            let posibles = ahora + espera
            let incompatibles = Self.sinBeneficio(posibles, indice)
            let union = posibles.filter { !incompatibles.contains($0.id) }
            let total = Totales.sumaSinRepetir(union, aPapelera: rutasPapelera) + (indice?.adicionalAPFS(union) ?? 0)
            potencialUsuario = max(bytesInmediatos, total)
            let extras = espera.filter { !incompatibles.contains($0.id) }
            rutasEnEspera = ReservasMaximo(raices: extras.flatMap { $0.rutas.map(\.path) })
            requiereNuevoAnalisis = extras.contains(where: \.requiereReposoMaximo)
        }
    }
}
