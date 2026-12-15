import AppKit
import CryptoKit
import Foundation

// Optimización sin pérdida de apps instaladas como root (/Applications: Microsoft Word ↔ PowerPoint, Zoom…),
// limpieza auditada de servicios huérfanos de /Library, escudos preventivos (Brave DiskCacheSize, Gradle init.d)
// y Guardián de meta de espacio libre (160–190 GB) con mantenimiento automático al cerrar apps.

// MARK: - Resultado estructurado del modo unificado de administrador (--maximo-root)

struct ResultadoMaximoRoot: Codable, Sendable {
    var ok: Bool
    var cancelado: Bool
    var liberadoMedido: Int64
    var accionesOk: Int
    var accionesFallidas: Int
    var serviciosQuitados: Int
    var archivosComprimidos: Int
    var archivosClonados: Int
    var cltComprimidos: Int
    var sleepimageDesactivado: Bool
    var detalles: [String]
    var errores: [String]
}

// MARK: - Optimización APFS sin pérdida de apps de root (LZFSE Tipo 12 + Clones CoW entre suites)

enum OptimizadorAppsRoot {
    static let cltRuta = "/Library/Developer/CommandLineTools"

    /// Solo viaja la huella. El proceso elevado redescubre los candidatos por sí mismo.
    static func identidadAprobada(_ ruta: String) -> String? {
        let app = Rutas.padre(ruta) == "/Applications" && ruta.lowercased().hasSuffix(".app")
        let servicio = ["/Library/LaunchDaemons", "/Library/LaunchAgents"].contains(Rutas.padre(ruta))
            && ruta.hasSuffix(".plist")
        guard app || servicio, Rutas.real(URL(fileURLWithPath: ruta)) == ruta else { return nil }
        func identidad(_ ruta: String, tipo: mode_t) -> String? {
            var st = stat()
            guard lstat(ruta, &st) == 0, st.st_mode & S_IFMT == tipo, st.st_uid == 0,
                  st.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            return "\(ruta)\0\(st.st_dev):\(st.st_ino):\(st.st_size):\(st.st_ctimespec.tv_sec):\(st.st_ctimespec.tv_nsec)"
        }
        let plist = app ? ruta + "/Contents/Info.plist" : ruta
        guard let raiz = identidad(ruta, tipo: app ? S_IFDIR : S_IFREG),
              let ficha = identidad(plist, tipo: S_IFREG),
              Rutas.real(URL(fileURLWithPath: plist)) == plist,
              let hash = Huella.sha256(URL(fileURLWithPath: plist)) else { return nil }
        var datos = [raiz, ficha, hash]
        if servicio {
            guard let d = NSDictionary(contentsOfFile: plist),
                  let programa = (d["Program"] as? String) ?? (d["ProgramArguments"] as? [String])?.first else { return nil }
            if programa.hasPrefix("/Library/PrivilegedHelperTools/") {
                guard Rutas.padre(programa) == "/Library/PrivilegedHelperTools" else { return nil }
                var st = stat()
                if lstat(programa, &st) == 0 {
                    guard Rutas.real(URL(fileURLWithPath: programa)) == programa,
                          let helper = identidad(programa, tipo: S_IFREG) else { return nil }
                    datos.append(helper)
                } else if errno != ENOENT { return nil }
            }
        }
        return SHA256.hash(data: Data(datos.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func huellaValida(_ valor: String) -> Bool {
        valor.utf8.count == 64 && valor.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func aprobada(_ ruta: String, en seleccion: Set<String>?) -> Bool {
        guard let seleccion else { return true } // El modo independiente conserva sus propias comprobaciones.
        guard let hash = identidadAprobada(ruta) else { return false }
        return seleccion.contains(hash)
    }

    private static let compiladoresActivos: Set<String> = [
        "clang", "clang++", "swift", "swiftc", "swift-frontend", "xcodebuild", "ld",
    ]

    /// Banderas prohibidas al re-comprimir clones ya comprimidos (permite `UF_COMPRESSED`, rechaza inmutables/SIP/dataless).
    private static let banderasProhibidasClonLZVN: UInt32 = Clonador.banderasProhibidas
        | UInt32(SF_APPEND) | UInt32(SF_RESTRICTED) | UInt32(SF_NOUNLINK) | UInt32(SF_DATALESS)

    struct AppRoot: Identifiable, Sendable {
        var id: String { ruta }
        let ruta: String
        let nombre: String
        let bundleID: String
        let equipo: String?
        let abierta: Bool
    }

    struct Resumen: Sendable {
        let apps: [AppRoot]
        /// Ahorro estimado por deduplicación APFS CoW entre apps de la misma suite (p. ej. Word ↔ PowerPoint).
        let ahorroClonacion: Int64
        let archivosClonables: Int
        /// Ahorro estimado por compresión LZFSE Tipo 12 sobre los archivos que quedan únicos sin comprimir
        /// y por la mejora de clones DECMPFS Tipo 8 (LZVN) → Tipo 12 (LZFSE) en suites de apps.
        let ahorroCompresion: Int64
        let archivosComprimibles: Int
        /// Ahorro estimado por compresión LZFSE Tipo 12 en `/Library/Developer/CommandLineTools`.
        let ahorroCLT: Int64
        let archivosCLT: Int

        init(apps: [AppRoot], ahorroClonacion: Int64, archivosClonables: Int,
             ahorroCompresion: Int64, archivosComprimibles: Int,
             ahorroCLT: Int64 = 0, archivosCLT: Int = 0) {
            self.apps = apps
            self.ahorroClonacion = ahorroClonacion
            self.archivosClonables = archivosClonables
            self.ahorroCompresion = ahorroCompresion
            self.archivosComprimibles = archivosComprimibles
            self.ahorroCLT = ahorroCLT
            self.archivosCLT = archivosCLT
        }

        var ahorroTotal: Int64 { ahorroClonacion + ahorroCompresion + ahorroCLT }
        var appsAbiertas: [String] { apps.filter(\.abierta).map(\.nombre) }
    }

    struct ParClonable: Sendable {
        let fuente: String
        let copia: String
        let tamano: Int64
        let ocupaCopia: Int64
    }

    /// Apps en `/Applications` propiedad de `root`, que no son de Apple ni están protegidas por SIP (`SF_RESTRICTED`).
    static func candidatas(procesos: Procesos? = nil) -> [AppRoot] {
        guard !Rutas.casaDePrueba else { return [] }
        let p = procesos ?? Procesos.capturar()
        var r: [AppRoot] = []
        let base = URL(fileURLWithPath: "/Applications")
        for h in Rutas.hijos(base) where h.pathExtension.lowercased() == "app" {
            let real = Rutas.real(h)
            guard real.hasPrefix("/Applications/") else { continue }
            var st = stat()
            guard lstat(real, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == 0,
                  (st.st_flags & UInt32(SF_RESTRICTED)) == 0,
                  let info = NSDictionary(contentsOfFile: real + "/Contents/Info.plist"),
                  let id = (info["CFBundleIdentifier"] as? String)?.lowercased(),
                  !id.isEmpty,
                  !id.hasPrefix("com.apple.") else { continue }
            // Excluir apps cuya actualización haya ocurrido hace menos de 24 h (evita tocar updates a medias).
            var stPlist = stat()
            if lstat(real + "/Contents/Info.plist", &stPlist) == 0,
               Date().timeIntervalSince1970 - TimeInterval(stPlist.st_mtimespec.tv_sec) < 86400 {
                continue
            }
            let display = (info["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let nombre = display ?? h.deletingPathExtension().lastPathComponent
            let equipo = FirmaDeCodigo.equipo(real)
            let abierta = p.appAbierta([id, nombre]) != nil
            r.append(AppRoot(ruta: real, nombre: nombre, bundleID: id, equipo: equipo, abierta: abierta))
        }
        return r.sorted { $0.nombre < $1.nombre }
    }

    /// Busca archivos idénticos (≥ 64 KiB) aún sin clonar dentro y entre apps de la misma suite (mismo Team ID,
    /// como Word ↔ PowerPoint y duplicados intra-app como plantillas `.dotx`, `.icns` o diccionarios en rutas distintas).
    static func paresClonables(en apps: [AppRoot]) -> [ParClonable] {
        var porEquipo: [String: [AppRoot]] = [:]
        for a in apps {
            guard let eq = a.equipo, !eq.isEmpty else { continue }
            porEquipo[eq, default: []].append(a)
        }
        var pares: [ParClonable] = []
        let fm = FileManager.default
        let minTam: Int64 = 65_536

        struct ClaveTamano: Hashable {
            let dev: Int32
            let tamano: Int64
        }
        struct Entrada {
            let ruta: String
            let url: URL
            let appIdx: Int
            let tamano: Int64
            let ocupa: Int64
            let inodo: UInt64
            let dev: Int32
            let banderas: UInt32
            let cidResource: UInt64
            var comprimido: Bool { (banderas & UInt32(UF_COMPRESSED)) != 0 }
        }
        struct Candidato {
            let ent: Entrada
            let cid: UInt64
            let info: Privado.Info?
            /// Identifica el grupo de clones APFS (si `cid != 0`, clones exactos comparten la misma clave; si no, su inodo).
            var datos: String { cid != 0 ? "c\(cid)" : "i\(ent.inodo)" }
            var copias: UInt32 { info?.copias ?? 0 }
        }

        func antes(_ a: Candidato, _ b: Candidato) -> Bool {
            if a.ent.comprimido != b.ent.comprimido { return a.ent.comprimido }
            if a.ent.ocupa != b.ent.ocupa { return a.ent.ocupa < b.ent.ocupa }
            if a.ent.appIdx != b.ent.appIdx { return a.ent.appIdx < b.ent.appIdx }
            return a.ent.ruta < b.ent.ruta
        }

        for eq in porEquipo.keys.sorted() {
            let grupo = porEquipo[eq] ?? []
            guard !grupo.isEmpty else { continue }
            // Orden determinista de las apps del equipo (permite dedup tanto entre apps como intra-app).
            let ordenadas = grupo.sorted { $0.nombre != $1.nombre ? $0.nombre < $1.nombre : $0.ruta < $1.ruta }
            var porTamano: [ClaveTamano: [Entrada]] = [:]
            var rutasVistas = Set<String>()

            for (appIdx, app) in ordenadas.enumerated() {
                let prefijo = app.ruta + "/"
                guard let en = fm.enumerator(at: URL(fileURLWithPath: app.ruta),
                                             includingPropertiesForKeys: [.fileContentIdentifierKey]) else { continue }
                for case let u as URL in en {
                    let ruta = u.path
                    guard rutasVistas.insert(ruta).inserted else { continue }
                    var st = stat()
                    guard lstat(ruta, &st) == 0,
                          (st.st_mode & S_IFMT) == S_IFREG,
                          st.st_nlink == 1,
                          Int64(st.st_size) >= minTam,
                          (st.st_flags & Clonador.banderasProhibidas) == 0 else { continue }
                    let rel = ruta.hasPrefix(prefijo) ? String(ruta.dropFirst(prefijo.count)) : u.lastPathComponent
                    // Nunca tocar archivos de recibo ni firma (_CodeSignature / _MASReceipt / Info.plist / PkgInfo).
                    if rel.hasPrefix("Contents/_CodeSignature/") || rel.hasPrefix("Contents/_MASReceipt/")
                        || rel.contains("/_CodeSignature/") || rel.contains("/_MASReceipt/")
                        || rel == "Contents/Info.plist" || rel == "Contents/PkgInfo" { continue }
                    let v = try? u.resourceValues(forKeys: [.fileContentIdentifierKey])
                    let cidResource = (v?.allValues[.fileContentIdentifierKey] as? NSNumber)?.uint64Value ?? 0
                    let ocupa = Int64(st.st_blocks) * 512
                    let ent = Entrada(ruta: ruta, url: u, appIdx: appIdx, tamano: Int64(st.st_size), ocupa: ocupa,
                                      inodo: st.st_ino, dev: st.st_dev, banderas: st.st_flags, cidResource: cidResource)
                    porTamano[ClaveTamano(dev: st.st_dev, tamano: ent.tamano), default: []].append(ent)
                }
            }

            let clavesOrdenadas = porTamano.keys.sorted {
                $0.dev != $1.dev ? $0.dev < $1.dev : $0.tamano < $1.tamano
            }
            for clave in clavesOrdenadas {
                guard let entradas = porTamano[clave], entradas.count >= 2 else { continue }
                let cands: [Candidato] = entradas.map { ent in
                    let info = Privado.consultar(ent.ruta)
                    let cidPriv = info?.clon ?? 0
                    let cid = cidPriv != 0 ? cidPriv : ent.cidResource
                    return Candidato(ent: ent, cid: cid, info: info)
                }
                // Si todos ya comparten el mismo cloneID (o inodo), no hay nada que clonar ni leer del disco.
                guard Set(cands.map(\.datos)).count >= 2 else { continue }

                // Agrupar por huella parcial sin recalcularla.
                var porParcial: [String: [Candidato]] = [:]
                for c in cands {
                    guard let hp = Huella.parcial(c.ent.url, tamano: c.ent.tamano) else { continue }
                    porParcial[hp, default: []].append(c)
                }

                for hp in porParcial.keys.sorted() {
                    guard let grupoParcial = porParcial[hp], grupoParcial.count >= 2 else { continue }
                    guard Set(grupoParcial.map(\.datos)).count >= 2 else { continue }

                    // `Huella.parcial` cubre el archivo entero hasta 128 KiB; por encima, confirmar con SHA-256 completo.
                    let gruposExactos: [[Candidato]]
                    if clave.tamano > 131_072 {
                        var porSha: [String: [Candidato]] = [:]
                        for c in grupoParcial {
                            guard let sha = Huella.sha256(c.ent.url) else { continue }
                            porSha[sha, default: []].append(c)
                        }
                        gruposExactos = porSha.keys.sorted().compactMap { k in
                            guard let g = porSha[k], g.count >= 2 else { return nil }
                            return g
                        }
                    } else {
                        gruposExactos = [grupoParcial]
                    }

                    for exacto in gruposExactos {
                        let porDatos = Dictionary(grouping: exacto, by: \.datos).mapValues { $0.sorted(by: antes) }
                        guard porDatos.count >= 2 else { continue }

                        // Elegir la mejor fuente:
                        // 1) Ya comprimida (`UF_COMPRESSED`, menor `ocupa`), para que las copias hereden LZFSE.
                        // 2) Si ninguna está comprimida, un grupo con clones externos (sus bloques no se liberarían).
                        // 3) Si no, una entrada sin compartir (`count == 1 && copias <= 1`), para que el Paso 1 la comprima
                        //    y el Paso 2 la clone ya comprimida al resto.
                        // 4) En último caso, el grupo más numeroso (menos archivos que sustituir).
                        let comprimidas = exacto.filter { $0.ent.comprimido }
                        let fuente: Candidato
                        if let mejorComp = comprimidas.min(by: antes) {
                            fuente = mejorComp
                        } else if let ext = porDatos.values
                            .filter({ g in
                                guard let rep = g.first else { return false }
                                return rep.copias > 0 && Int(rep.copias) > g.count
                            })
                            .compactMap(\.first)
                            .min(by: antes) {
                            fuente = ext
                        } else if let unica = porDatos.values
                            .filter({ $0.count == 1 && $0[0].copias <= 1 })
                            .compactMap(\.first)
                            .min(by: antes) {
                            fuente = unica
                        } else {
                            fuente = porDatos.values.max { a, b in
                                if a.count != b.count { return a.count < b.count }
                                return antes(b[0], a[0])
                            }![0]
                        }

                        for claveDatos in porDatos.keys.sorted() where claveDatos != fuente.datos {
                            guard let miembros = porDatos[claveDatos] else { continue }
                            let copias = miembros.filter { $0.ent.inodo != fuente.ent.inodo }
                            guard !copias.isEmpty else { continue }
                            let rep = copias[0]
                            // Si existe al menos un clon externo fuera de este grupo (`refcnt > copias.count`),
                            // sustituir solo estas entradas no liberaría los bloques compartidos.
                            guard rep.copias == 0 || Int(rep.copias) <= copias.count else { continue }

                            if copias.count == 1 {
                                let m = copias[0]
                                let ahorro = m.ent.comprimido
                                    ? m.ent.ocupa
                                    : (m.info.map { min($0.privado, m.ent.ocupa) } ?? m.ent.ocupa)
                                guard ahorro > 0 else { continue }
                                pares.append(ParClonable(fuente: fuente.ent.ruta, copia: m.ent.ruta,
                                                         tamano: m.ent.tamano, ocupaCopia: ahorro))
                            } else {
                                // Varias copias comparten entre sí el mismo `cid != 0`: al clonar TODAS las del grupo
                                // desde `fuente`, el bloque común se libera exactamente una vez (sin doble conteo).
                                let ahorroGrupo = copias.map(\.ent.ocupa).max() ?? 0
                                guard ahorroGrupo > 0 else { continue }
                                for (i, m) in copias.enumerated() {
                                    pares.append(ParClonable(fuente: fuente.ent.ruta, copia: m.ent.ruta,
                                                             tamano: m.ent.tamano, ocupaCopia: i == 0 ? ahorroGrupo : 0))
                                }
                            }
                        }
                    }
                }
            }
        }
        return pares
    }

    // MARK: - Clones DECMPFS Tipo 8 (LZVN) → Tipo 12 (LZFSE) en suites de apps

    private struct GrupoClonLZVN: Sendable {
        let rutas: [String]
        let appRutas: Set<String>
        let tamano: Int64
        let ocupa: Int64
    }

    /// Agrupa archivos comprimidos en DECMPFS Tipo 8 (LZVN) que comparten el mismo `cloneID` entre apps del mismo
    /// Team ID (p. ej. Word ↔ PowerPoint), únicamente cuando `rutas.count >= 2` y `refcnt == rutas.count` (sin clones
    /// externos), excluyendo archivos críticos de firma/recibo.
    private static func gruposClonesLZVNEnSuite(_ apps: [AppRoot], excluir: Set<String> = []) -> [GrupoClonLZVN] {
        var porEquipo: [String: [AppRoot]] = [:]
        for a in apps {
            guard let eq = a.equipo, !eq.isEmpty else { continue }
            porEquipo[eq, default: []].append(a)
        }
        struct ClaveClon: Hashable {
            let dev: Int32
            let cid: UInt64
        }
        struct Miembro {
            let ruta: String
            let appRuta: String
            let tamano: Int64
            let ocupa: Int64
            let inodo: UInt64
            let refcnt: UInt32
        }

        let fm = FileManager.default
        var grupos: [GrupoClonLZVN] = []

        for eq in porEquipo.keys.sorted() {
            let grupoApps = (porEquipo[eq] ?? []).sorted {
                $0.nombre != $1.nombre ? $0.nombre < $1.nombre : $0.ruta < $1.ruta
            }
            guard !grupoApps.isEmpty else { continue }
            var porClon: [ClaveClon: [Miembro]] = [:]
            var rutasVistas = Set<String>()

            for app in grupoApps {
                let prefijo = app.ruta + "/"
                guard let en = fm.enumerator(at: URL(fileURLWithPath: app.ruta),
                                             includingPropertiesForKeys: [.fileContentIdentifierKey]) else { continue }
                for case let u as URL in en {
                    let ruta = u.path
                    guard ruta.hasPrefix(prefijo),
                          rutasVistas.insert(ruta).inserted,
                          !excluir.contains(ruta) else { continue }
                    var st = stat()
                    guard lstat(ruta, &st) == 0,
                          (st.st_mode & S_IFMT) == S_IFREG,
                          st.st_uid == 0,
                          st.st_nlink == 1,
                          (st.st_flags & UInt32(UF_COMPRESSED)) != 0,
                          (st.st_flags & banderasProhibidasClonLZVN) == 0 else { continue }
                    let ocupa = Int64(st.st_blocks) * 512
                    let tamano = Int64(st.st_size)
                    guard ocupa >= 8_192,
                          tamano >= Compresor.tamanoMinimo,
                          tamano <= Compresor.tamanoMaximo else { continue }
                    let rel = String(ruta.dropFirst(prefijo.count))
                    if rel.hasPrefix("Contents/_CodeSignature/") || rel.hasPrefix("Contents/_MASReceipt/")
                        || rel.contains("/_CodeSignature/") || rel.contains("/_MASReceipt/")
                        || rel == "Contents/Info.plist" || rel == "Contents/PkgInfo"
                        || Compresor.esArchivoCriticoDeApp(ruta, raizApp: app.ruta) { continue }
                    guard let info = Privado.consultar(ruta) else { continue }
                    let cid: UInt64
                    if info.clon != 0 {
                        cid = info.clon
                    } else {
                        let v = try? u.resourceValues(forKeys: [.fileContentIdentifierKey])
                        cid = (v?.allValues[.fileContentIdentifierKey] as? NSNumber)?.uint64Value ?? 0
                    }
                    guard cid != 0, info.copias >= 2 else { continue }
                    porClon[ClaveClon(dev: st.st_dev, cid: cid), default: []].append(
                        Miembro(ruta: ruta, appRuta: app.ruta, tamano: tamano, ocupa: ocupa,
                                inodo: st.st_ino, refcnt: info.copias)
                    )
                }
            }

            let clavesOrdenadas = porClon.keys.sorted {
                $0.dev != $1.dev ? $0.dev < $1.dev : $0.cid < $1.cid
            }
            for clave in clavesOrdenadas {
                guard let miembros = porClon[clave], miembros.count >= 2 else { continue }
                let esperado = UInt32(miembros.count)
                guard miembros.allSatisfy({ $0.refcnt == esperado }) else { continue }
                guard Set(miembros.map(\.inodo)).count == miembros.count else { continue }
                let tam = miembros[0].tamano
                guard miembros.allSatisfy({ $0.tamano == tam }) else { continue }
                guard miembros.allSatisfy({ Compresor.tipoDecmpfs($0.ruta) == 8 }) else { continue }
                let ordenados = miembros.sorted { $0.ruta < $1.ruta }
                let ocupa = ordenados.map(\.ocupa).max() ?? ordenados[0].ocupa
                grupos.append(GrupoClonLZVN(
                    rutas: ordenados.map(\.ruta),
                    appRutas: Set(ordenados.map(\.appRuta)),
                    tamano: tam,
                    ocupa: ocupa
                ))
            }
        }
        return grupos
    }

    /// Estima en paralelo el ahorro real (una sola vez por grupo de clones) de actualizar clones Tipo 8 (LZVN) a Tipo 12 (LZFSE).
    private static func estimarClonesLZVNEnSuite(_ apps: [AppRoot], excluir: Set<String> = []) -> [(grupo: GrupoClonLZVN, ahorro: Int64)] {
        let grupos = gruposClonesLZVNEnSuite(apps, excluir: excluir)
        guard !grupos.isEmpty else { return [] }
        final class CajaAhorros: @unchecked Sendable { var valores: [Int: Int64] = [:] }
        let caja = CajaAhorros()
        let candado = NSLock()
        DispatchQueue.concurrentPerform(iterations: grupos.count) { j in
            let g = grupos[j]
            let est = Compresor.estimar(g.rutas[0], tamano: g.tamano, ocupa: g.ocupa)
            let ahorro: Int64 = est >= 4_096 ? est : 0
            candado.lock()
            caja.valores[j] = ahorro
            candado.unlock()
        }
        var res: [(grupo: GrupoClonLZVN, ahorro: Int64)] = []
        for j in grupos.indices {
            if let a = caja.valores[j], a > 0 {
                res.append((grupos[j], a))
            }
        }
        return res
    }

    /// Recomprime grupos completos de clones DECMPFS Tipo 8 (LZVN) → Tipo 12 (LZFSE) en suites de apps cerradas
    /// (p. ej. Word ↔ PowerPoint) sin romper el enlace CoW, y valida la firma criptográfica estricta de cada app tocada.
    static func recomprimirClonesLZVNEnSuite(_ apps: [AppRoot]) -> (ahorro: Int64, comprimidos: Int, clonados: Int) {
        let r = recomprimirClonesLZVNEnSuiteInterno(apps, temporalBase: nil)
        return (r.ahorro, r.comprimidos, r.clonados)
    }

    private static func recomprimirClonesLZVNEnSuiteInterno(
        _ apps: [AppRoot],
        temporalBase: String?
    ) -> (ahorro: Int64, comprimidos: Int, clonados: Int, appsTocadas: [String], errores: [String]) {
        guard geteuid() == 0, !apps.isEmpty else { return (0, 0, 0, [], []) }
        let procesosInicial = Procesos.capturar()
        let abiertos = ArchivosAbiertos.ahora()
        guard procesosInicial.fiable, abiertos.leidos else { return (0, 0, 0, [], []) }

        let elegibles = apps.filter { app in
            procesosInicial.appAbierta([app.bundleID, app.nombre]) == nil
                && procesosInicial.actualizadorEnMarcha(id: app.bundleID, ruta: app.ruta) == nil
        }
        guard !elegibles.isEmpty else { return (0, 0, 0, [], []) }

        let grupos = gruposClonesLZVNEnSuite(elegibles)
        guard !grupos.isEmpty else { return (0, 0, 0, [], []) }

        let appsPorRuta = Dictionary(uniqueKeysWithValues: elegibles.map { ($0.ruta, $0) })
        var ahorroTotal: Int64 = 0
        var totalComprimidos = 0
        var totalClonados = 0
        var archivosPorApp: [String: [String]] = [:]
        var appsEnUso = Set<String>()
        var errores: [String] = []

        for (idx, grupo) in grupos.enumerated() {
            // Re-verificar periódicamente que el usuario no abrió ninguna app de la suite durante la optimización.
            if idx > 0 && idx % 40 == 0 {
                let p = Procesos.capturar()
                if !p.fiable { break }
                for app in elegibles where !appsEnUso.contains(app.ruta) {
                    if p.appAbierta([app.bundleID, app.nombre]) != nil
                        || p.actualizadorEnMarcha(id: app.bundleID, ruta: app.ruta) != nil {
                        appsEnUso.insert(app.ruta)
                    }
                }
            }
            if !grupo.appRutas.isDisjoint(with: appsEnUso) { continue }
            let hayAbierto = grupo.rutas.contains { ruta in
                abiertos.hayAbierto(rutaReal: Rutas.real(URL(fileURLWithPath: ruta))) != nil
            }
            if hayAbierto { continue }
            guard Compresor.estimar(grupo.rutas[0], tamano: grupo.tamano, ocupa: grupo.ocupa) >= 4_096 else { continue }

            let res = Compresor.comprimirGrupoDeClones(rutas: grupo.rutas, apps: true, paraRoot: true)
            if res.comprimidos > 0 || res.clonados > 0 {
                ahorroTotal += res.ahorro
                totalComprimidos += res.comprimidos
                totalClonados += res.clonados
                for ruta in grupo.rutas {
                    if let appRuta = grupo.appRutas.first(where: { ruta.hasPrefix($0 + "/") }) {
                        archivosPorApp[appRuta, default: []].append(ruta)
                    }
                }
            }
        }

        // Comprobar la firma criptográfica estricta de cada app tocada tras recomprimir clones LZVN.
        var appsTocadas: [String] = []
        for rutaApp in archivosPorApp.keys.sorted() {
            guard let app = appsPorRuta[rutaApp] else { continue }
            if FirmaDeCodigo.comprobar(app.ruta) == .valida {
                appsTocadas.append(app.nombre)
            } else {
                fputs("AVISO: firma no validó en \(app.nombre) tras recomprimir clones LZVN; revirtiendo.\n", stderr)
                errores.append("La firma de \(app.nombre) no validó tras actualizar clones LZVN; se revirtió.")
                let archivos = archivosPorApp[rutaApp] ?? []
                if !archivos.isEmpty {
                    if let tb = temporalBase {
                        _ = Compresor.descomprimirComoRoot(archivos, raiz: app.ruta, temporalBase: tb)
                    } else {
                        let tmpRollback = "/private/var/tmp/limpiadormac-lzvn-rb-\(UUID().uuidString)"
                        if mkdir(tmpRollback, 0o700) == 0 {
                            _ = Compresor.descomprimirComoRoot(archivos, raiz: app.ruta, temporalBase: tmpRollback)
                            if !Compresor.tieneRestos(tmpRollback) {
                                let restos = (try? FileManager.default.contentsOfDirectory(atPath: tmpRollback)) ?? []
                                if restos.isEmpty { _ = rmdir(tmpRollback) }
                            }
                        }
                    }
                }
            }
        }
        return (ahorroTotal, totalComprimidos, totalClonados, appsTocadas, errores)
    }

    // MARK: - Optimización sin pérdida de Command Line Tools (/Library/Developer/CommandLineTools)

    private static func compiladorEnMarcha(_ procesos: Procesos? = nil) -> String? {
        let p = procesos ?? Procesos.capturar()
        guard p.fiable else { return "un proceso activo (no se pudo comprobar la lista de procesos)" }
        if let activo = p.programas.first(where: { compiladoresActivos.contains(Rutas.nombre($0.ruta).lowercased()) }) {
            return activo.visible
        }
        return nil
    }

    /// Estima (solo lectura) el ahorro LZFSE Tipo 12 en `/Library/Developer/CommandLineTools`
    /// (incluyendo mejora DECMPFS Tipo 8 → Tipo 12 y archivos de 4–16 KiB).
    static func estimarCLT() -> (ahorro: Int64, archivos: Int) {
        guard !Rutas.casaDePrueba else { return (0, 0) }
        var st = stat()
        guard lstat(cltRuta, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == 0,
              (st.st_flags & UInt32(SF_RESTRICTED)) == 0 else { return (0, 0) }
        let c = Compresion(raices: [cltRuta], minDias: 1, apps: true, ignorarCtime: true)
        let b = Compresor.buscar(c, abiertos: ArchivosAbiertos(), estimar: true, ignorarAbiertos: true, paraRoot: true)
        return (b.ahorro, b.candidatos.count)
    }

    /// Comprime en LZFSE Tipo 12 `/Library/Developer/CommandLineTools` ejecutándose como `root`,
    /// comprobando que no haya ningún compilador ni enlazador activo antes y durante los lotes.
    static func optimizarCLTComoRoot() -> (ahorro: Int64, comprimidos: Int, error: String?) {
        guard geteuid() == 0 else {
            return (0, 0, "Se necesitan privilegios de administrador para optimizar Command Line Tools.")
        }
        guard !Rutas.casaDePrueba else { return (0, 0, nil) }
        var stCLT = stat()
        guard lstat(cltRuta, &stCLT) == 0,
              (stCLT.st_mode & S_IFMT) == S_IFDIR,
              stCLT.st_uid == 0,
              (stCLT.st_flags & UInt32(SF_RESTRICTED)) == 0 else {
            return (0, 0, nil)
        }
        let procesos = Procesos.capturar()
        if let activo = compiladorEnMarcha(procesos) {
            return (0, 0, "Espera a que termine \(activo) antes de optimizar Command Line Tools.")
        }

        let tempBase = "/private/var/tmp/limpiadormac-clt-\(UUID().uuidString)"
        guard mkdir(tempBase, 0o700) == 0 else {
            return (0, 0, "No pude crear la carpeta temporal en /private/var/tmp para Command Line Tools.")
        }
        defer {
            if Compresor.tieneRestos(tempBase) {
                fputs("AVISO: se conservó la carpeta temporal \(tempBase) porque contiene respaldos de seguridad.\n", stderr)
            } else {
                let restos = (try? FileManager.default.contentsOfDirectory(atPath: tempBase)) ?? []
                if restos.isEmpty {
                    _ = rmdir(tempBase)
                } else {
                    fputs("AVISO: se conservó la carpeta temporal \(tempBase) con \(restos.count) elemento(s) pendientes.\n", stderr)
                }
            }
        }
        var stTmp = stat()
        guard lstat(tempBase, &stTmp) == 0, stCLT.st_dev == stTmp.st_dev else {
            return (0, 0, "Command Line Tools y /private/var/tmp están en volúmenes distintos.")
        }

        let res = Compresor.comprimirComoRoot(raiz: cltRuta, temporalBase: tempBase, enUso: {
            Self.compiladorEnMarcha()
        })
        if let uso = res.enUsoPor {
            return (res.ahorro, res.comprimidos, "Se detuvo la optimización de Command Line Tools porque empezó a ejecutarse \(uso).")
        }
        if res.comprimidos == 0, let fallo = res.fallos.first {
            return (0, 0, fallo)
        }
        return (res.ahorro, res.comprimidos, nil)
    }

    /// Escaneo 100 % de solo lectura para mostrar en «Liberar al máximo» cuánto espacio real se libera optimizando
    /// apps de root y Command Line Tools sin borrar nada (sin doble conteo entre clonación y compresión).
    static func escanear(procesos: Procesos? = nil) -> Resumen? {
        guard !Rutas.casaDePrueba else { return nil }
        let apps = candidatas(procesos: procesos)
        let pares = apps.isEmpty ? [] : paresClonables(en: apps)
        let rutasClonadas = Set(pares.map(\.copia))
        let ahorroClon = pares.reduce(Int64(0)) { $0 + $1.ocupaCopia }

        let abiertos = ArchivosAbiertos()
        var ahorroComp: Int64 = 0
        var archivosComp = 0
        var appsUtiles: [AppRoot] = []
        let appsConClones = Set(pares.flatMap { par -> [String] in
            apps.filter { par.fuente.hasPrefix($0.ruta + "/") || par.copia.hasPrefix($0.ruta + "/") }.map(\.ruta)
        })

        let lzvnEstimados = apps.isEmpty ? [] : estimarClonesLZVNEnSuite(apps, excluir: rutasClonadas)
        var lzvnPorApp: [String: Int64] = [:]
        for item in lzvnEstimados {
            for rutaApp in item.grupo.appRutas {
                lzvnPorApp[rutaApp, default: 0] += item.ahorro
            }
        }

        for app in apps {
            let c = Compresion(raices: [app.ruta], minDias: 1, apps: true, ignorarCtime: true)
            let b = Compresor.buscar(c, abiertos: abiertos, estimar: true, excluir: rutasClonadas,
                                     ignorarAbiertos: true, paraRoot: true)
            let ahorroLZVNApp = lzvnPorApp[app.ruta] ?? 0
            let vale = (b.ahorro + ahorroLZVNApp) >= 20_000_000 || appsConClones.contains(app.ruta)
            if vale {
                appsUtiles.append(app)
                ahorroComp += b.ahorro
                archivosComp += b.candidatos.count
            }
        }
        // Sumar los grupos de clones LZVN (DECMPFS Tipo 8 → Tipo 12) exactamente UNA vez por grupo.
        let rutasUtiles = Set(appsUtiles.map(\.ruta))
        for item in lzvnEstimados where item.grupo.appRutas.isSubset(of: rutasUtiles) {
            ahorroComp += item.ahorro
            archivosComp += item.grupo.rutas.count
        }

        let clt = estimarCLT()
        let cltVale = clt.ahorro >= 10_000_000
        let ahorroCLT: Int64 = cltVale ? clt.ahorro : 0
        let archivosCLT: Int = cltVale ? clt.archivos : 0

        let appsValen = (ahorroClon + ahorroComp) >= 20_000_000 && !appsUtiles.isEmpty
        guard appsValen || cltVale else { return nil }
        return Resumen(
            apps: appsValen ? appsUtiles.sorted { $0.nombre < $1.nombre } : [],
            ahorroClonacion: appsValen ? ahorroClon : 0,
            archivosClonables: appsValen ? pares.count : 0,
            ahorroCompresion: appsValen ? ahorroComp : 0,
            archivosComprimibles: appsValen ? archivosComp : 0,
            ahorroCLT: ahorroCLT,
            archivosCLT: archivosCLT
        )
    }

    // MARK: - Ejecución auditada como root (--optimizar-apps-root)

    private static func optimizarAppsRootCore(aprobadas: Set<String>? = nil) -> (
        codigo: Int32, ahorro: Int64, comprimidos: Int, clonados: Int,
        apps: [String], errores: [String], mensajeStderr: String?
    ) {
        guard geteuid() == 0 else {
            return (1, 0, 0, 0, [], ["Se necesitan privilegios de administrador para optimizar apps de root."],
                    "ERROR: --optimizar-apps-root requiere privilegios de administrador.")
        }
        let procesos = Procesos.capturar()
        guard procesos.fiable else {
            return (4, 0, 0, 0, [], ["No se pudo comprobar qué apps están abiertas."], nil)
        }
        let apps = candidatas(procesos: procesos).filter {
            aprobada($0.ruta, en: aprobadas) && procesos.actualizadorEnMarcha(id: $0.bundleID, ruta: $0.ruta) == nil
        }
        guard !apps.isEmpty else {
            return (0, 0, 0, 0, [], [], nil)
        }

        // Carpeta temporal en el mismo volumen APFS que /Applications (/private/var/tmp está en Macintosh HD - Data).
        let tempBase = "/private/var/tmp/limpiadormac-root-\(UUID().uuidString)"
        guard mkdir(tempBase, 0o700) == 0 else {
            return (2, 0, 0, 0, [], ["No pude crear carpeta temporal en /private/var/tmp."],
                    "ERROR: no pude crear carpeta temporal en /private/var/tmp.")
        }
        var conservarTemp = false
        defer {
            if conservarTemp || Compresor.tieneRestos(tempBase) {
                fputs("AVISO: se conservó la carpeta temporal \(tempBase) porque contiene respaldos de seguridad.\n", stderr)
            } else {
                let restos = (try? FileManager.default.contentsOfDirectory(atPath: tempBase)) ?? []
                if restos.isEmpty {
                    _ = rmdir(tempBase)
                } else {
                    fputs("AVISO: se conservó la carpeta temporal \(tempBase) con \(restos.count) elemento(s) pendientes.\n", stderr)
                }
            }
        }

        var stApps = stat(); var stTmp = stat()
        guard lstat("/Applications", &stApps) == 0, lstat(tempBase, &stTmp) == 0, stApps.st_dev == stTmp.st_dev else {
            return (3, 0, 0, 0, [], ["/Applications y /private/var/tmp están en volúmenes distintos."],
                    "ERROR: /Applications y /private/var/tmp están en volúmenes distintos.")
        }

        let cerradas = apps.filter { !$0.abierta }
        guard !cerradas.isEmpty else {
            let abiertas = apps.map(\.nombre).joined(separator: ", ")
            return (4, 0, 0, 0, [], ["Cierra primero \(abiertas) antes de optimizarlas."],
                    "ABIERTAS: Cierra primero \(abiertas).")
        }

        // Verificar firma válida ANTES de tocar ninguna app.
        var validas: [AppRoot] = []
        for app in cerradas {
            if FirmaDeCodigo.comprobar(app.ruta) == .valida {
                validas.append(app)
            }
        }
        guard !validas.isEmpty else {
            return (5, 0, 0, 0, [], ["Ninguna app tenía firma válida antes de empezar."],
                    "ERROR: ninguna app tenía firma válida antes de empezar.")
        }

        var ahorroTotal: Int64 = 0
        var totalComprimidos = 0
        var totalClonados = 0
        var appsTocadas: [String] = []
        var appsConFalloFirma = Set<String>()
        var errores: [String] = []

        // Paso 1: Comprimir en LZFSE Tipo 12 las apps elegibles (excluyendo las copias que luego se clonarán).
        let pares = paresClonables(en: validas)
        let rutasQueSeClonaran = Set(pares.map(\.copia))

        for app in validas {
            // Si la app tiene candidatos (o será fuente de clones), comprimirla primero para que los clones hereden LZFSE.
            let c = Compresion(raices: [app.ruta], minDias: 1, apps: true, ignorarCtime: true)
            let abiertos = ArchivosAbiertos.ahora()
            guard abiertos.leidos else { continue }
            let busq = Compresor.buscar(c, abiertos: abiertos, estimar: true, excluir: rutasQueSeClonaran,
                                        ignorarAbiertos: false, paraRoot: true)
            guard busq.ahorro >= 2_000_000, aprobada(app.ruta, en: aprobadas) else { continue }
            let res = Compresor.comprimirComoRoot(raiz: app.ruta, temporalBase: tempBase, excluir: rutasQueSeClonaran, enUso: {
                let p = Procesos.capturar()
                guard p.fiable else { return "No se pudo verificar si la app está abierta." }
                return p.appAbierta([app.bundleID, app.nombre])
                    ?? p.actualizadorEnMarcha(id: app.bundleID, ruta: app.ruta)
            })
            if res.comprimidos > 0 {
                if FirmaDeCodigo.comprobar(app.ruta) == .valida {
                    ahorroTotal += res.ahorro
                    totalComprimidos += res.comprimidos
                    if !appsTocadas.contains(app.nombre) { appsTocadas.append(app.nombre) }
                } else {
                    // Rollback inmediato si la firma fallara.
                    appsConFalloFirma.insert(app.ruta)
                    _ = Compresor.descomprimirComoRoot(res.archivos, raiz: app.ruta, temporalBase: tempBase)
                    fputs("AVISO: firma no validó en \(app.nombre) tras comprimir; revertida.\n", stderr)
                    errores.append("Firma no validó en \(app.nombre) tras comprimir; se revirtió.")
                }
            }
        }

        // Paso 2: Clonar (CoW) archivos idénticos entre y dentro de apps de la misma suite (heredando compresión LZFSE de la fuente).
        if !pares.isEmpty {
            let procesosPaso2 = Procesos.capturar()
            let abiertos = ArchivosAbiertos.ahora()
            if procesosPaso2.fiable && abiertos.leidos {
                let appsCerradasPaso2 = validas.filter { app in
                    aprobada(app.ruta, en: aprobadas) && !appsConFalloFirma.contains(app.ruta)
                        && procesosPaso2.appAbierta([app.bundleID, app.nombre]) == nil
                        && procesosPaso2.actualizadorEnMarcha(id: app.bundleID, ruta: app.ruta) == nil
                }
                var respaldosPorApp: [String: [(original: String, respaldo: String, ahorro: Int64)]] = [:]
                for (idx, par) in pares.enumerated() {
                    guard appsCerradasPaso2.contains(where: { par.fuente.hasPrefix($0.ruta + "/") }),
                          let appDestino = appsCerradasPaso2.first(where: { par.copia.hasPrefix($0.ruta + "/") }) else { continue }
                    guard let stF = Compresor.EstadoArchivo(ruta: par.fuente), stF.esRegular,
                          let stC = Compresor.EstadoArchivo(ruta: par.copia), stC.esRegular,
                          stF.tamano == stC.tamano, stF.dispositivo == stC.dispositivo, stF.inodo != stC.inodo,
                          stC.enlaces == 1,
                          (stC.banderas & Clonador.banderasProhibidas) == 0,
                          abiertos.hayAbierto(rutaReal: Rutas.real(URL(fileURLWithPath: par.copia))) == nil else { continue }
                    let tmpClon = "\(tempBase)/clon-\(idx)"
                    guard clonefile(par.fuente, tmpClon, UInt32(CLONE_NOFOLLOW)) == 0 else { continue }
                    guard Compresor.mismoContenido(par.copia, tmpClon, tamano: stC.tamano) else {
                        unlink(tmpClon)
                        continue
                    }
                    // Igualar permisos temporales, xattrs, ACL, dueño/grupo, permisos finales, banderas y fechas al original de destino.
                    guard chmod(tmpClon, 0o600) == 0,
                          Compresor.igualarAtributos(de: par.copia, en: tmpClon),
                          Compresor.igualarACL(de: par.copia, en: tmpClon),
                          lchown(tmpClon, stC.dueno, stC.grupo) == 0,
                          chmod(tmpClon, stC.modo & 0o7777) == 0 else {
                        unlink(tmpClon)
                        continue
                    }
                    // Preservar UF_COMPRESSED de la fuente (el clon comparte sus bloques) y copiar el resto de banderas de stC.
                    let banderasClon = (stC.banderas & ~UInt32(UF_COMPRESSED)) | (stF.banderas & UInt32(UF_COMPRESSED))
                    guard let stClon = Compresor.EstadoArchivo(ruta: tmpClon) else {
                        unlink(tmpClon)
                        continue
                    }
                    if stClon.banderas != banderasClon {
                        guard lchflags(tmpClon, banderasClon) == 0 else {
                            unlink(tmpClon)
                            continue
                        }
                    }
                    guard Compresor.ponerFechas(tmpClon, stC),
                          let stCAhora = Compresor.EstadoArchivo(ruta: par.copia),
                          stCAhora.sinCambios(desde: stC) else {
                        unlink(tmpClon)
                        continue
                    }
                    // Intercambio atómico: el original queda en tmpClon hasta validar firma.
                    guard renamex_np(tmpClon, par.copia, UInt32(RENAME_SWAP)) == 0 else {
                        unlink(tmpClon)
                        continue
                    }
                    let ahorroPar = min(stC.ocupa, par.ocupaCopia)
                    respaldosPorApp[appDestino.ruta, default: []].append((par.copia, tmpClon, ahorroPar))
                }
                // Validar firma de cada app destino antes de borrar los originales en tmpBase.
                for rutaApp in respaldosPorApp.keys.sorted() {
                    guard let lista = respaldosPorApp[rutaApp] else { continue }
                    if FirmaDeCodigo.comprobar(rutaApp) == .valida {
                        for item in lista {
                            unlink(item.respaldo)
                            ahorroTotal += item.ahorro
                            totalClonados += 1
                        }
                        if let nombre = validas.first(where: { $0.ruta == rutaApp })?.nombre, !appsTocadas.contains(nombre) {
                            appsTocadas.append(nombre)
                        }
                    } else {
                        appsConFalloFirma.insert(rutaApp)
                        // Rollback atómico completo de la app si fallara la firma.
                        for item in lista {
                            if renamex_np(item.respaldo, item.original, UInt32(RENAME_SWAP)) == 0 {
                                unlink(item.respaldo)
                            } else {
                                conservarTemp = true
                                let err = String(cString: strerror(errno))
                                fputs("ERROR: no pude revertir \(item.original) desde \(item.respaldo) (\(err)); se conserva \(tempBase).\n", stderr)
                            }
                        }
                        fputs("AVISO: firma no validó en \(rutaApp) tras clonar; revertida.\n", stderr)
                        errores.append("Firma no validó en \(Rutas.nombre(rutaApp)) tras clonar; se revirtió.")
                    }
                }
            }
        }

        // Paso 3: Actualizar en bloque clones compartidos DECMPFS Tipo 8 (LZVN) → Tipo 12 (LZFSE) en la misma suite
        // (p. ej. Word ↔ PowerPoint) sin romper el enlace CoW y con validación final de firma.
        let appsParaLZVN = validas.filter { !appsConFalloFirma.contains($0.ruta) && aprobada($0.ruta, en: aprobadas) }
        if !appsParaLZVN.isEmpty {
            let lzvn = recomprimirClonesLZVNEnSuiteInterno(appsParaLZVN, temporalBase: tempBase)
            ahorroTotal += lzvn.ahorro
            totalComprimidos += lzvn.comprimidos
            totalClonados += lzvn.clonados
            for nombre in lzvn.appsTocadas where !appsTocadas.contains(nombre) {
                appsTocadas.append(nombre)
            }
            errores.append(contentsOf: lzvn.errores)
        }

        return (0, ahorroTotal, totalComprimidos, totalClonados, appsTocadas, errores, nil)
    }

    static func optimizarAppsRootInterno(aprobadas: Set<String>? = nil) -> (ahorro: Int64, comprimidos: Int, clonados: Int, apps: [String], errores: [String]) {
        let r = optimizarAppsRootCore(aprobadas: aprobadas)
        return (r.ahorro, r.comprimidos, r.clonados, r.apps, r.errores)
    }

    /// Ejecuta la optimización sin pérdida sobre las apps de root descubiertas en `/Applications` (nunca toma rutas de argv).
    /// Comprueba firma estricta antes y después de cada app; si fallara, revierte automáticamente.
    static func ejecutarComoRoot() -> Int32 {
        let r = optimizarAppsRootCore()
        if let msg = r.mensajeStderr {
            fputs("\(msg)\n", stderr)
        }
        guard r.codigo == 0 else { return r.codigo }
        let listaApps = r.apps.isEmpty ? "ninguna" : r.apps.joined(separator: ", ")
        print("OPTIMIZADO_ROOT_OK\t\(r.ahorro)\t\(r.comprimidos)\t\(r.clonados)\t\(listaApps)")
        fflush(stdout)
        return 0
    }

    /// Invoca `--optimizar-apps-root` sobre el propio ejecutable de LimpiadorMac mediante diálogo nativo de contraseña/Touch ID.
    static func optimizarConContrasena(appsNombres: [String]) -> (ok: Bool, liberado: Int64, detalle: String) {
        guard let ejecutable = Bundle.main.executablePath,
              !ejecutable.contains("\n"), !ejecutable.contains("\r"),
              FileManager.default.isExecutableFile(atPath: ejecutable) else {
            return (false, 0, "No encontré el ejecutable de LimpiadorMac para ejecutar la optimización.")
        }
        let cmd = "\(DatosDelSistema.comillas(ejecutable)) --optimizar-apps-root"
        let escapado = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let lista = appsNombres.isEmpty ? "apps instaladas" : Formato.lista(appsNombres)
        let prompt = "LimpiadorMac necesita tu contraseña de administrador para comprimir y deduplicar sin borrar nada: \(lista)."
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .replacingOccurrences(of: "\u{2029}", with: " ")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let guion = "do shell script \"\(escapado)\" with prompt \"\(prompt)\" with administrator privileges without altering line endings"
        let antes = InfoDisco.libreAhora()
        let r = Shell.comando("/usr/bin/osascript", ["-e", guion], limite: 900)
        guard r.estado == 0 else {
            let low = r.salida.lowercased()
            if low.contains("user canceled") || r.salida.contains("-128") {
                return (false, 0, "Cancelaste la contraseña de administrador: no se tocó nada.")
            }
            if r.salida.contains("ABIERTAS:") {
                let linea = r.salida.components(separatedBy: CharacterSet.newlines)
                    .first { $0.contains("ABIERTAS:") } ?? "Cierra las apps antes de optimizarlas."
                return (false, 0, linea.replacingOccurrences(of: "ABIERTAS: ", with: ""))
            }
            return (false, 0, "No se pudo completar la optimización (código \(r.estado)).")
        }
        let despues = Medidor.estabilizar()
        let medido = max(0, despues - antes)
        // Parsear resumen estructurado del subproceso si existe.
        var comp = 0, clon = 0, reportado: Int64 = 0
        var appsHechas = lista
        if let linea = r.salida.components(separatedBy: CharacterSet.newlines)
            .last(where: { $0.hasPrefix("OPTIMIZADO_ROOT_OK\t") }) {
            let p = linea.split(separator: "\t").map(String.init)
            if p.count >= 5 {
                reportado = Int64(p[1]) ?? 0
                comp = Int(p[2]) ?? 0
                clon = Int(p[3]) ?? 0
                appsHechas = p[4]
            }
        }
        let liberado = max(medido, reportado)
        Historial.registrar(["apps root optimizadas\t\(liberado)\t\(appsHechas) (comprimidos \(comp), clonados \(clon))"])
        return (true, liberado, "Optimización sin pérdida completada (\(appsHechas)): \(Formato.numero(comp)) comprimidos en LZFSE y \(Formato.numero(clon)) clones APFS. Ahorro real: \(Formato.bytes(liberado)).")
    }

    // MARK: - Limpieza auditada de servicios huérfanos en /Library (--limpiar-servicios-huerfanos)

    /// Re-escanea como root `DatosDelSistema.servicios(...)` y elimina únicamente LaunchDaemons/LaunchAgents/Helpers
    /// cuya app dueña ya no existe, validando estrictamente cada ruta sin aceptar argumentos arbitrarios.
    static func limpiarServiciosHuerfanosInterno(procesos: Procesos? = nil, aprobados: Set<String>? = nil) -> (quitados: Int, liberado: Int64) {
        guard geteuid() == 0 else { return (0, 0) }
        let p = procesos ?? Procesos.capturar()
        guard p.fiable else { return (0, 0) }
        let apps = AppsInstaladas.cargar()
        let restos = DatosDelSistema.servicios(apps: apps, programas: Set(p.programas.map(\.ruta)))
        var quitados = 0
        var liberado: Int64 = 0
        for resto in restos {
            guard !resto.enMarcha, aprobada(resto.id, en: aprobados) else { continue }
            let plist = resto.id
            guard plist.hasPrefix("/Library/LaunchDaemons/") || plist.hasPrefix("/Library/LaunchAgents/"),
                  plist.hasSuffix(".plist"), !plist.contains("/../"), !plist.hasSuffix("/..") else { continue }
            var st = stat()
            guard lstat(plist, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
                  let d = NSDictionary(contentsOfFile: plist) as? [String: Any],
                  let etiqueta = d["Label"] as? String, !etiqueta.lowercased().hasPrefix("com.apple.") else { continue }
            let ahora = Procesos.capturar()
            guard ahora.fiable, ahora.abiertos.leidos,
                  let ejecutable = (d["Program"] as? String) ?? (d["ProgramArguments"] as? [String])?.first,
                  !ahora.programas.contains(where: { $0.ruta == ejecutable }),
                  ahora.abiertos.hayAbierto(rutaReal: ejecutable) == nil,
                  ahora.abiertos.hayAbierto(rutaReal: plist) == nil,
                  aprobada(plist, en: aprobados) else { continue }
            let esDaemon = plist.hasPrefix("/Library/LaunchDaemons/")
            if esDaemon {
                _ = Shell.comando("/bin/launchctl", ["bootout", "system/" + etiqueta], limite: 10)
            } else {
                let uidStr = Shell.ejecutar("/usr/bin/stat", ["-f", "%u", "/dev/console"], limite: 5)
                    .salida.trimmingCharacters(in: .whitespacesAndNewlines)
                if !uidStr.isEmpty, uidStr != "0" {
                    _ = Shell.comando("/bin/launchctl", ["bootout", "gui/\(uidStr)/" + etiqueta], limite: 10)
                }
            }
            guard aprobada(plist, en: aprobados) else { continue }
            if let programa = (d["Program"] as? String) ?? (d["ProgramArguments"] as? [String])?.first,
               programa.hasPrefix("/Library/PrivilegedHelperTools/"), !programa.contains("/../"), !programa.hasSuffix("/..") {
                let realProg = Rutas.real(URL(fileURLWithPath: programa))
                if realProg == programa, Rutas.padre(realProg) == Rutas.real(URL(fileURLWithPath: "/Library/PrivilegedHelperTools")) {
                    var stP = stat()
                    if lstat(realProg, &stP) == 0, (stP.st_mode & S_IFMT) == S_IFREG, unlink(realProg) == 0 {
                        liberado += Int64(stP.st_blocks) * 512
                    }
                }
            }
            var actual = stat()
            if lstat(plist, &actual) == 0, actual.st_dev == st.st_dev, actual.st_ino == st.st_ino,
               actual.st_ctimespec.tv_sec == st.st_ctimespec.tv_sec, actual.st_ctimespec.tv_nsec == st.st_ctimespec.tv_nsec,
               unlink(plist) == 0 {
                liberado += Int64(st.st_blocks) * 512
                quitados += 1
            }
        }
        return (quitados, liberado)
    }

    static func limpiarServiciosHuerfanosComoRoot() -> Int32 {
        guard geteuid() == 0 else {
            fputs("ERROR: requiere privilegios de administrador.\n", stderr)
            return 1
        }
        let procesos = Procesos.capturar()
        guard procesos.fiable else {
            fputs("ERROR: no pude verificar qué procesos están activos.\n", stderr)
            return 2
        }
        let r = limpiarServiciosHuerfanosInterno(procesos: procesos)
        print("SERVICIOS_LIMPIADOS_OK\t\(r.quitados)\t\(r.liberado)")
        fflush(stdout)
        return 0
    }

    static func limpiarServiciosHuerfanosConContrasena(cuantos: Int) -> (ok: Bool, liberado: Int64, detalle: String) {
        guard let ejecutable = Bundle.main.executablePath,
              !ejecutable.contains("\n"), !ejecutable.contains("\r"),
              FileManager.default.isExecutableFile(atPath: ejecutable) else {
            return (false, 0, "No encontré el ejecutable de LimpiadorMac.")
        }
        let cmd = "\(DatosDelSistema.comillas(ejecutable)) --limpiar-servicios-huerfanos"
        let escapado = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let prompt = "LimpiadorMac necesita tu contraseña de administrador para quitar \(cuantos) servicios de apps que ya desinstalaste."
        let guion = "do shell script \"\(escapado)\" with prompt \"\(prompt)\" with administrator privileges without altering line endings"
        let r = Shell.comando("/usr/bin/osascript", ["-e", guion], limite: 60)
        guard r.estado == 0 else {
            let low = r.salida.lowercased()
            return (false, 0, low.contains("user canceled") || r.salida.contains("-128")
                ? "Cancelaste la contraseña de administrador: no se borró nada."
                : "No se pudieron limpiar los servicios huérfanos (código \(r.estado)).")
        }
        var quitados = cuantos
        var liberado: Int64 = 0
        if let linea = r.salida.components(separatedBy: CharacterSet.newlines)
            .last(where: { $0.hasPrefix("SERVICIOS_LIMPIADOS_OK\t") }) {
            let p = linea.split(separator: "\t").map(String.init)
            if p.count >= 3 {
                quitados = Int(p[1]) ?? cuantos
                liberado = Int64(p[2]) ?? 0
            }
        }
        Historial.registrar(["servicios huérfanos quitados\t\(liberado)\t\(quitados) servicios"])
        return (true, liberado, "Quitados \(quitados) servicios huérfanos (\(Formato.bytes(liberado)) liberados y menos ruido en los registros de macOS).")
    }

    // MARK: - Modo unificado de administrador con una sola contraseña (--maximo-root)

    private static func desactivarSleepimageInterno() -> (ok: Bool, error: String?) {
        guard geteuid() == 0 else {
            return (false, "Se necesitan privilegios de administrador para desactivar sleepimage.")
        }
        let rPmset = Shell.comando("/usr/bin/pmset", ["-a", "hibernatemode", "0", "standby", "0"], limite: 15)
        guard rPmset.estado == 0 else {
            return (false, "No se pudo desactivar la hibernación con pmset (código \(rPmset.estado)).")
        }
        let rRm = Shell.comando("/bin/rm", ["-f", "/private/var/vm/sleepimage"], limite: 15)
        guard rRm.estado == 0 else {
            return (false, "Se desactivó la hibernación, pero no se pudo borrar /private/var/vm/sleepimage (código \(rRm.estado)).")
        }
        return (true, nil)
    }

    /// Punto de entrada CLI unificado como root (`--maximo-root`). Acepta ÚNICAMENTE flags estrictamente en lista blanca
    /// (nunca rutas ni comandos arbitrarios desde `argv`), ejecuta cada paso con sus comprobaciones de seguridad y emite
    /// `MAXIMO_ROOT_JSON\t<base64>` por stdout.
    static func ejecutarMaximoRoot(argumentos: [String]) -> Int32 {
        guard geteuid() == 0 else {
            fputs("ERROR: --maximo-root requiere privilegios de administrador.\n", stderr)
            return 1
        }

        // Parseo estricto de lista blanca: se ignora cualquier flag desconocido, ruta o `.restaurarSleepimage`.
        var acciones: [DatosDelSistema.AccionSistema] = []
        var appsAprobadas = Set<String>()
        var serviciosAprobados = Set<String>()
        var hacerCLT = false
        var hacerSleepimage = false

        for arg in argumentos {
            if arg.hasPrefix("--servicios-aprobados=") || arg.hasPrefix("--apps-aprobadas=") {
                let csv = arg.drop(while: { $0 != "=" }).dropFirst()
                let tokens = csv.split(separator: ",", omittingEmptySubsequences: false).map { String($0) }
                guard !tokens.isEmpty, tokens.allSatisfy(huellaValida) else { return 2 }
                if arg.hasPrefix("--servicios-aprobados=") {
                    serviciosAprobados.formUnion(tokens)
                } else {
                    appsAprobadas.formUnion(tokens)
                }
            } else if arg == "--optimizar-clt" {
                hacerCLT = true
            } else if arg == "--desactivar-sleepimage" {
                hacerSleepimage = true
            } else if arg.hasPrefix("--acciones=") {
                let csv = String(arg.dropFirst("--acciones=".count))
                for bruto in csv.split(separator: ",") {
                    let token = bruto.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let acc = DatosDelSistema.AccionSistema(rawValue: token),
                          acc != .restaurarSleepimage else { continue }
                    if !acciones.contains(acc) { acciones.append(acc) }
                }
            }
        }
        if hacerSleepimage {
            acciones.removeAll { $0 == .desactivarSleepimage }
        }

        let antes = InfoDisco.libreAhora()
        var res = ResultadoMaximoRoot(
            ok: false,
            cancelado: false,
            liberadoMedido: 0,
            accionesOk: 0,
            accionesFallidas: 0,
            serviciosQuitados: 0,
            archivosComprimidos: 0,
            archivosClonados: 0,
            cltComprimidos: 0,
            sleepimageDesactivado: false,
            detalles: [],
            errores: []
        )

        // 1. Acciones fijas de sistema (`DatosDelSistema.AccionSistema`), reutilizando las mismas comprobaciones de seguridad.
        if !acciones.isEmpty {
            let requiereProcesos = acciones.contains(.simbolosSistema) || acciones.contains(.restosXcodeSistema)
            let procesosAcciones: Procesos? = requiereProcesos ? Procesos.capturar() : nil

            for acc in acciones {
                if acc == .restosXcodeSistema {
                    if !DatosDelSistema.xcodes().isEmpty {
                        res.accionesFallidas += 1
                        res.errores.append("Xcode sigue instalado en este Mac: no se borraron los componentes de sistema.")
                        continue
                    }
                    guard let p = procesosAcciones, p.fiable,
                          p.appAbierta(["com.apple.dt.Xcode", "Xcode"]) == nil else {
                        res.accionesFallidas += 1
                        res.errores.append("Cierra Xcode antes de limpiar sus restos de sistema.")
                        continue
                    }
                } else if acc == .simbolosSistema {
                    guard let p = procesosAcciones, p.fiable,
                          p.appAbierta(["com.apple.dt.Xcode", "com.apple.dt.Instruments", "Xcode", "Instruments"]) == nil else {
                        res.accionesFallidas += 1
                        res.errores.append("Cierra Xcode e Instruments antes de vaciar la caché de símbolos del sistema.")
                        continue
                    }
                } else if acc == .sdkAnteriorCLT || acc == .commandLineTools {
                    let p = Procesos.capturar()
                    guard p.fiable else {
                        res.accionesFallidas += 1
                        res.errores.append("No se pudo comprobar si hay compiladores activos antes de modificar Command Line Tools.")
                        continue
                    }
                    if acc == .commandLineTools {
                        let sel = Shell.comando("/usr/bin/env", ["-u", "DEVELOPER_DIR", "/usr/bin/xcode-select", "-p"], limite: 5)
                        let developer = sel.salida.trimmingCharacters(in: .whitespacesAndNewlines)
                        let app = String(developer.dropLast("/Contents/Developer".count))
                        var st = stat()
                        guard lstat(cltRuta, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == 0,
                              Rutas.real(URL(fileURLWithPath: cltRuta)) == cltRuta,
                              sel.estado == 0, developer.hasSuffix(".app/Contents/Developer"),
                              Rutas.real(URL(fileURLWithPath: developer)) == developer,
                              let info = NSDictionary(contentsOfFile: app + "/Contents/Info.plist"),
                              info["CFBundleIdentifier"] as? String == "com.apple.dt.Xcode",
                              FileManager.default.isExecutableFile(atPath: developer + "/usr/bin/xcodebuild"),
                              p.abiertos.leidos, p.abiertos.hayAbierto(dentroDe: cltRuta) == nil else {
                            res.accionesFallidas += 1
                            res.errores.append("Se conservaron las Command Line Tools. Debe estar seleccionado Xcode y las herramientas deben estar libres.")
                            continue
                        }
                    }
                    if let activo = compiladorEnMarcha(p) {
                        res.accionesFallidas += 1
                        res.errores.append("Espera a que termine \(activo) antes de ejecutar «\(acc.titulo)».")
                        continue
                    }
                } else if acc == .desactivarSleepimage {
                    let rs = desactivarSleepimageInterno()
                    if rs.ok {
                        res.accionesOk += 1
                        res.sleepimageDesactivado = true
                        res.detalles.append(acc.titulo)
                    } else {
                        res.accionesFallidas += 1
                        if let err = rs.error { res.errores.append(err) }
                    }
                    continue
                }

                let r = Shell.comando("/bin/sh", ["-c", acc.comandoFijo], limite: 180)
                if r.estado == 0 {
                    res.accionesOk += 1
                    res.detalles.append(acc.titulo)
                } else {
                    res.accionesFallidas += 1
                    res.errores.append("\(acc.titulo): no se pudo completar (código \(r.estado)).")
                }
            }
        }

        // 2. Servicios huérfanos en /Library.
        if !serviciosAprobados.isEmpty {
            let procesosServ = Procesos.capturar()
            if !procesosServ.fiable {
                res.errores.append("No se pudo verificar qué procesos están activos para limpiar servicios huérfanos.")
            } else {
                let s = limpiarServiciosHuerfanosInterno(procesos: procesosServ, aprobados: serviciosAprobados)
                res.serviciosQuitados = s.quitados
                if s.quitados > 0 {
                    res.detalles.append("Servicios huérfanos quitados: \(s.quitados) (\(Formato.bytes(s.liberado)))")
                }
            }
        }

        // 3. Optimización sin pérdida de apps instaladas como root (LZFSE + clones CoW + clones LZVN → LZFSE).
        if !appsAprobadas.isEmpty {
            let opt = optimizarAppsRootInterno(aprobadas: appsAprobadas)
            res.archivosComprimidos = opt.comprimidos
            res.archivosClonados = opt.clonados
            res.errores.append(contentsOf: opt.errores)
            if opt.comprimidos > 0 || opt.clonados > 0 {
                let lista = opt.apps.isEmpty ? "apps del sistema" : opt.apps.joined(separator: ", ")
                res.detalles.append("Apps optimizadas (\(lista)): \(Formato.numero(opt.comprimidos)) comprimidos y \(Formato.numero(opt.clonados)) clones (\(Formato.bytes(opt.ahorro)))")
            }
        }

        // 4. Optimización sin pérdida de Command Line Tools (/Library/Developer/CommandLineTools).
        if hacerCLT {
            let clt = optimizarCLTComoRoot()
            res.cltComprimidos = clt.comprimidos
            if let err = clt.error {
                res.errores.append(err)
            }
            if clt.comprimidos > 0 {
                res.detalles.append("Command Line Tools optimizado: \(Formato.numero(clt.comprimidos)) archivos (\(Formato.bytes(clt.ahorro)))")
            }
        }

        // 5. Desactivar sleepimage (sin interpolación de shell).
        if hacerSleepimage && !res.sleepimageDesactivado {
            let rs = desactivarSleepimageInterno()
            if rs.ok {
                res.sleepimageDesactivado = true
                res.detalles.append("Imagen de hibernación (sleepimage) desactivada")
            } else if let err = rs.error {
                res.errores.append(err)
            }
        }

        let despues = Medidor.estabilizar()
        let medido = max(0, despues - antes)
        res.liberadoMedido = medido
        res.ok = res.accionesFallidas == 0 && res.errores.isEmpty

        if let datos = try? JSONEncoder().encode(res) {
            let b64 = datos.base64EncodedString()
            print("MAXIMO_ROOT_JSON\t\(b64)")
            fflush(stdout)
        }
        return 0
    }

    /// Invoca `--maximo-root` en una única elevación `osascript` (una sola contraseña/Touch ID) pasando únicamente
    /// flags fijos en lista blanca (cero rutas proporcionadas por el usuario).
    static func lanzarMaximoRootConContrasena(
        acciones: [DatosDelSistema.AccionSistema],
        serviciosHuerfanos: Bool,
        optimizarAppsRoot: Bool,
        optimizarCLT: Bool,
        desactivarSleepimage: Bool,
        resumenPrompt: String,
        appsAprobadas: [String],
        serviciosAprobados: [String]
    ) -> ResultadoMaximoRoot {
        func fallo(cancelado: Bool = false, error: String) -> ResultadoMaximoRoot {
            ResultadoMaximoRoot(
                ok: false,
                cancelado: cancelado,
                liberadoMedido: 0,
                accionesOk: 0,
                accionesFallidas: 0,
                serviciosQuitados: 0,
                archivosComprimidos: 0,
                archivosClonados: 0,
                cltComprimidos: 0,
                sleepimageDesactivado: false,
                detalles: [],
                errores: [error]
            )
        }

        guard let ejecutable = Bundle.main.executablePath,
              !ejecutable.contains("\n"), !ejecutable.contains("\r"),
              FileManager.default.isExecutableFile(atPath: ejecutable) else {
            return fallo(error: "No encontré el ejecutable de LimpiadorMac para ejecutar las tareas de administrador.")
        }

        var accionesValidas: [DatosDelSistema.AccionSistema] = []
        for a in acciones where a != .restaurarSleepimage {
            if desactivarSleepimage && a == .desactivarSleepimage { continue }
            if !accionesValidas.contains(a) { accionesValidas.append(a) }
        }

        var flags: [String] = ["--maximo-root"]
        if !accionesValidas.isEmpty {
            flags.append("--acciones=" + accionesValidas.map(\.rawValue).joined(separator: ","))
        }
        if serviciosHuerfanos {
            guard !serviciosAprobados.isEmpty, serviciosAprobados.allSatisfy(huellaValida) else {
                return fallo(error: "No pude verificar la selección de servicios. Vuelve a analizar.")
            }
            flags.append("--servicios-aprobados=" + serviciosAprobados.joined(separator: ","))
        }
        if optimizarAppsRoot {
            guard !appsAprobadas.isEmpty, appsAprobadas.allSatisfy(huellaValida) else {
                return fallo(error: "No pude verificar la selección de apps. Vuelve a analizar.")
            }
            flags.append("--apps-aprobadas=" + appsAprobadas.joined(separator: ","))
        }
        if optimizarCLT { flags.append("--optimizar-clt") }
        if desactivarSleepimage { flags.append("--desactivar-sleepimage") }

        guard flags.count > 1 else {
            return ResultadoMaximoRoot(
                ok: true,
                cancelado: false,
                liberadoMedido: 0,
                accionesOk: 0,
                accionesFallidas: 0,
                serviciosQuitados: 0,
                archivosComprimidos: 0,
                archivosClonados: 0,
                cltComprimidos: 0,
                sleepimageDesactivado: false,
                detalles: [],
                errores: []
            )
        }

        let cmd = ([DatosDelSistema.comillas(ejecutable)] + flags).joined(separator: " ")
        let escapado = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let promptBase = resumenPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "LimpiadorMac necesita tu contraseña de administrador para ejecutar la limpieza y optimización del sistema."
            : resumenPrompt
        let prompt = promptBase
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .replacingOccurrences(of: "\u{2029}", with: " ")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let guion = "do shell script \"\(escapado)\" with prompt \"\(prompt)\" with administrator privileges without altering line endings"

        let antes = InfoDisco.libreAhora()
        let r = Shell.comando("/usr/bin/osascript", ["-e", guion], limite: 1200)
        if r.estado != 0 {
            let low = r.salida.lowercased()
            if low.contains("user canceled") || r.salida.contains("-128") {
                return fallo(cancelado: true, error: "Cancelaste la contraseña de administrador: no se tocó nada.")
            }
            if r.agotado {
                return fallo(error: "La operación de administrador superó el tiempo límite (20 minutos).")
            }
        }

        let lineas = r.salida.components(separatedBy: CharacterSet.newlines)
        if let linea = lineas.last(where: { $0.hasPrefix("MAXIMO_ROOT_JSON\t") }) {
            let b64 = String(linea.dropFirst("MAXIMO_ROOT_JSON\t".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let datos = Data(base64Encoded: b64),
               var decoded = try? JSONDecoder().decode(ResultadoMaximoRoot.self, from: datos) {
                let despues = Medidor.estabilizar()
                let medido = max(0, despues - antes)
                decoded.liberadoMedido = medido
                let resumenLog = decoded.detalles.isEmpty
                    ? "acciones=\(decoded.accionesOk), servicios=\(decoded.serviciosQuitados), comp=\(decoded.archivosComprimidos), clon=\(decoded.archivosClonados), clt=\(decoded.cltComprimidos)"
                    : decoded.detalles.joined(separator: " · ")
                Historial.registrar(["modo máximo administrador\t\(decoded.liberadoMedido)\t\(resumenLog)"])
                return decoded
            }
        }

        return fallo(error: "No se pudo completar la operación de administrador (código \(r.estado)).")
    }
}

// MARK: - Escudos Preventivos para Mantener ≥ 160–190 GB Libres

enum EscudosPreventivos {
    /// Tope de caché en disco de Brave Browser (política nativa Chromium `DiskCacheSize`): 256 MiB en vez de 1.6+ GB.
    static let topeCacheBraveBytes = 268_435_456
    private static let dominioBrave = "com.brave.Browser"
    private static let claveBrave = "DiskCacheSize"

    static var braveInstalado: Bool {
        FileManager.default.fileExists(atPath: "/Applications/Brave Browser.app")
            || FileManager.default.fileExists(atPath: Rutas.enHome("Library/Application Support/BraveSoftware").path)
    }

    static var escudoBraveActivo: Bool {
        let r = Shell.ejecutar("/usr/bin/defaults", ["read", dominioBrave, claveBrave], limite: 4)
        guard r.estado == 0, let n = Int(r.salida.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return n > 0 && n <= topeCacheBraveBytes
    }

    @discardableResult
    static func activarEscudoBrave(_ activar: Bool) -> Bool {
        let args = activar
            ? ["write", dominioBrave, claveBrave, "-integer", "\(topeCacheBraveBytes)"]
            : ["delete", dominioBrave, claveBrave]
        let r = Shell.ejecutar("/usr/bin/defaults", args, limite: 5)
        return r.estado == 0 || !activar
    }

    /// Script de retención automática para Gradle 8.11+ (`~/.gradle/init.d/limpiadormac-cache.init.gradle`).
    static func rutaScriptGradle(en home: URL = Rutas.home) -> URL {
        home.appendingPathComponent(".gradle/init.d/limpiadormac-cache.init.gradle")
    }

    static var gradleInstalado: Bool {
        FileManager.default.fileExists(atPath: Rutas.enHome(".gradle").path)
    }

    static func escudoGradleActivo(en home: URL = Rutas.home) -> Bool {
        FileManager.default.fileExists(atPath: rutaScriptGradle(en: home).path)
    }

    static let contenidoScriptGradle = """
    // Generado por LimpiadorMac (totalmente reversible desde «Liberar al máximo»).
    // Mantiene acotadas automáticamente las cachés de Gradle 8.11+ para conservar espacio libre.
    beforeSettings { settings ->
        settings.caches {
            releasedWrappers.removeUnusedEntriesAfterDays = 14
            snapshotWrappers.removeUnusedEntriesAfterDays = 7
            downloadedResources.removeUnusedEntriesAfterDays = 14
            createdResources.removeUnusedEntriesAfterDays = 7
            buildCache.removeUnusedEntriesAfterDays = 7
            daemonLogs.removeUnusedEntriesAfterDays = 7
        }
    }
    """

    @discardableResult
    static func activarEscudoGradle(_ activar: Bool, en home: URL = Rutas.home) -> Bool {
        let url = rutaScriptGradle(en: home)
        if activar {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(contenidoScriptGradle.utf8).write(to: url, options: .atomic)
                return true
            } catch {
                return false
            }
        } else {
            try? FileManager.default.removeItem(at: url)
            return true
        }
    }
}

// MARK: - Guardián de Meta (160 / 180 / 190 GB) + Observador «Al Cerrar App»

@MainActor
final class GuardianDisco: ObservableObject {
    static let compartido = GuardianDisco()
    static let metasSugeridasGB: [Int] = [160, 180, 190, 200]

    private static let claveMeta = LoteMaximo.claveMeta
    private static let claveAutoCerrar = "guardianAutoAlCerrarApps"

    @Published var metaGB: Int {
        didSet { UserDefaults.standard.set(metaGB, forKey: Self.claveMeta) }
    }
    @Published var autoAlCerrarApps: Bool {
        didSet {
            UserDefaults.standard.set(autoAlCerrarApps, forKey: Self.claveAutoCerrar)
            actualizarObservador()
        }
    }
    @Published private(set) var libreActual: Int64 = InfoDisco.libreAhora()
    @Published private(set) var ultimoEvento: String?
    @Published private(set) var trabajando = false

    private var observadorCierre: NSObjectProtocol?
    private var temporizador: Timer?

    /// Apps vigiladas por el Guardián al cerrarse: cuando el usuario las cierra, limpia su caché segura si supera
    /// el umbral y vuelve a comprimir la app en LZFSE si una actualización la descomprimió.
    private static let vigiladas: [String: (nombre: String, app: String, caches: [String], umbralBytes: Int64)] = [
        "com.brave.browser": ("Brave Browser", "/Applications/Brave Browser.app",
                              ["Library/Caches/BraveSoftware/Brave-Browser/Default/Cache",
                               "Library/Caches/BraveSoftware/Brave-Browser/Default/Code Cache"], 250_000_000),
        "com.google.antigravity": ("Antigravity", "/Applications/Antigravity.app",
                                   ["Library/Caches/com.google.antigravity"], 200_000_000),
        "com.openai.codex": ("ChatGPT", "/Applications/ChatGPT.app",
                             ["Library/Caches/Codex"], 100_000_000),
        "com.openai.chat": ("ChatGPT", "/Applications/ChatGPT.app",
                            ["Library/Caches/com.openai.chat"], 100_000_000),
        "com.google.android.studio": ("Android Studio", "/Applications/Android Studio.app",
                                      [], 0),
    ]

    private init() {
        self.metaGB = LoteMaximo.metaGB()
        self.autoAlCerrarApps = UserDefaults.standard.bool(forKey: Self.claveAutoCerrar)
        actualizarObservador()
        iniciarMonitor()
    }

    var metaBytes: Int64 { Int64(metaGB) * 1_000_000_000 }
    var cumpleMeta: Bool { libreActual >= metaBytes }
    var faltanParaMeta: Int64 { max(0, metaBytes - libreActual) }

    @MainActor
    func establecerMeta(_ gb: Int) {
        metaGB = min(1000, max(20, gb))
    }

    func refrescarDisco() {
        libreActual = InfoDisco.libreAhora()
    }

    private func iniciarMonitor() {
        temporizador?.invalidate()
        temporizador = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refrescarDisco() }
        }
    }

    private func actualizarObservador() {
        if let o = observadorCierre {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
            observadorCierre = nil
        }
        guard autoAlCerrarApps else { return }
        observadorCierre = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] nota in
            guard let app = nota.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let id = app.bundleIdentifier?.lowercased() else { return }
            Task { @MainActor in self?.alCerrarApp(bundleID: id) }
        }
    }

    private func alCerrarApp(bundleID: String) {
        guard autoAlCerrarApps, !trabajando, let cfg = Self.vigiladas[bundleID] else { return }
        guard Almacen.actual?.ocupado != true, !OrquestadorMaximo.compartido.enMarcha else { return }
        trabajando = true
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            let procesos = Procesos.capturar()
            let libre = await MainActor.run { Almacen.actual?.ocupado != true && !OrquestadorMaximo.compartido.enMarcha }
            guard libre, procesos.fiable, !ProteccionAgentes(procesos).impideCerrar(bundleID),
                  procesos.appAbierta([bundleID, cfg.nombre]) == nil else {
                await MainActor.run { self.trabajando = false }
                return
            }
            var ahorrado: Int64 = 0
            // 1. Limpiar caché segura si supera el umbral configurado.
            let inicio = Date()
            let candidatas = cfg.caches.compactMap { rel -> (URL, Int64)? in
                let u = Rutas.enHome(rel)
                guard Rutas.existe(u), Seguridad.sePuedeBorrar(u), !CachesMaximo200.reservarInstaladores(u),
                      CachesMaximo200.directorio(u), procesos.abiertos.hayAbierto(dentroDe: u.path) == nil else { return nil }
                return (u, Tamanos.recorriendo(u.path))
            }
            let total = candidatas.reduce(Int64(0)) { $0 + $1.1 }
            for (u, tam) in candidatas where total >= cfg.umbralBytes {
                do {
                    let inventario = try BorradoVerificado(u, analizado: inicio)
                    var ultimaComprobacion = Date.distantPast
                    try inventario.ejecutar(copias: [:], cancelado: { false }, sigueLibre: {
                        guard Date().timeIntervalSince(ultimaComprobacion) >= 1 else { return true }
                        let ahora = Procesos.capturar()
                        ultimaComprobacion = Date()
                        return ahora.fiable && ahora.abiertos.leidos
                            && !CachesMaximo200.reservarInstaladores(u)
                            && !ProteccionAgentes(ahora).impideCerrar(bundleID)
                            && ahora.appAbierta([bundleID, cfg.nombre]) == nil
                            && ahora.abiertos.hayAbierto(dentroDe: u.path) == nil
                    })
                    ahorrado += tam
                } catch { continue }
            }
            // 2. Si la app propia se actualizó y tiene >= 80 MB ahorrables en LZFSE, re-comprimirla con validación de firma.
            let procesosComp = Procesos.capturar()
            if procesosComp.fiable,
               !ProteccionAgentes(procesosComp).impideCerrar(bundleID),
               procesosComp.appAbierta([bundleID, cfg.nombre]) == nil,
               procesosComp.actualizadorEnMarcha(id: bundleID, ruta: cfg.app) == nil,
               Seguridad.appPropia(cfg.app) == cfg.app,
               FirmaDeCodigo.comprobar(cfg.app) == .valida {
                // Quitar clon transitorio `X/<bundleID>.code_sign_clone` (Brave/Chromium) para que los archivos sean comprimibles.
                _ = Compresor.limpiarClonDeFirmaSiCerrada(app: cfg.app, abiertos: procesosComp.abiertos)
                let c = Compresion(raices: [cfg.app], minDias: 0.01, apps: true, ignorarCtime: true)
                let busq = Compresor.buscar(c, abiertos: procesosComp.abiertos)
                if busq.ahorro >= 80_000_000 {
                    let res = Compresor.comprimir(c, enUso: {
                        let p = Procesos.capturar()
                        guard p.fiable, !ProteccionAgentes(p).impideCerrar(bundleID) else { return cfg.nombre }
                        return p.appAbierta([bundleID, cfg.nombre])
                            ?? p.actualizadorEnMarcha(id: bundleID, ruta: cfg.app)
                    })
                    if res.comprimidos > 0 {
                        if FirmaDeCodigo.comprobar(cfg.app) == .valida {
                            ahorrado += res.ahorro
                            AppsComprimidas.apuntar(app: cfg.app, nombre: cfg.nombre, identificador: bundleID,
                                                    version: AppsPropias.version(de: cfg.app), archivos: res.archivos)
                        } else {
                            _ = Compresor.descomprimir(res.archivos, raiz: cfg.app, apps: true)
                        }
                    }
                }
            }
            let ahorradoFinal = ahorrado
            if ahorradoFinal > 0 {
                Historial.registrar(["guardián al cerrar \(cfg.nombre)\t\(ahorradoFinal)\tautomático"])
            }
            let nuevoLibre = InfoDisco.libreAhora()
            await MainActor.run {
                self.libreActual = nuevoLibre
                self.trabajando = false
                if ahorradoFinal > 0 {
                    self.ultimoEvento = "Al cerrar \(cfg.nombre): +\(Formato.bytes(ahorradoFinal)) recuperados"
                    Almacen.actual?.refrescarTrasAccionExterna()
                }
            }
        }
    }
}
