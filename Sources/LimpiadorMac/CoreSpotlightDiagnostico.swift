import Darwin
import Foundation

/// Diagnóstico 100 % de solo lectura y reconstrucción limpia (sin contraseña) de `~/Library/Metadata/CoreSpotlight`.
/// CoreSpotlight guarda únicamente índices derivados de macOS (búsqueda, sugerencias y pipelines de embeddings):
/// reconstruirlo no borra correos, notas, mensajes ni archivos personales.
enum CoreSpotlightDiagnostico {
    struct Estado: Sendable, Equatable {
        let bytesFisicos: Int64
        let bytesPipeline: Int64
        let docIDs: Int?
        let objetosVivos: Int?
        let ratioInflado: Double?
        let pipelinesAtascados: [String]
        let ahorroEstimado: Int64
        var inflado: Bool {
            bytesFisicos >= 1_000_000_000 || !pipelinesAtascados.isEmpty || (ratioInflado ?? 0) >= 50
        }
        var resumen: String
    }

    private struct Inodo: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    private struct InfoJournals {
        var maxMtime: TimeInterval = 0
        var entradas: [Inodo: Int64] = [:]
        var cantidad: Int = 0

        var bytes: Int64 {
            entradas.values.reduce(0, +)
        }
    }

    /// Analiza en modo 100 % solo lectura `~/Library/Metadata/CoreSpotlight` (deduplicando hardlinks por dev:ino),
    /// lee `IndexDropReports/spotlight_heartbeat_last.plist` y `DocumentProcessing/PipelineStorage/*/bookmarks.json`.
    /// Devuelve `nil` si la carpeta no existe o ocupa menos de 100 MB (salvo en pruebas con `umbralMinimo`).
    static func analizar(en home: URL = Rutas.home, umbralMinimo: Int64 = 100_000_000) -> Estado? {
        let carpeta = home.appendingPathComponent("Library/Metadata/CoreSpotlight", isDirectory: true)
        var st = stat()
        guard lstat(carpeta.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        guard let realC = realpath(carpeta.path, nil) else { return nil }
        defer { free(realC) }
        let rutaReal = String(cString: realC)

        let pipelineRaiz = rutaReal + "/DocumentProcessing/PipelineStorage"
        let (bytesFisicos, bytesPipeline) = medirTamanosFisicos(en: rutaReal, pipelineRaiz: pipelineRaiz)
        guard bytesFisicos >= umbralMinimo else { return nil }

        let (docIDs, objetosVivos, ratioInflado) = leerHeartbeat(en: rutaReal)
        let pipelinesAtascados = detectarPipelinesAtascados(en: pipelineRaiz)
        let ahorroEstimado = max(0, bytesFisicos - 250_000_000)

        var partes: [String] = []
        if bytesPipeline > 0 {
            partes.append("CoreSpotlight ocupa \(Formato.bytes(bytesFisicos)) físicos (\(Formato.bytes(bytesPipeline)) en PipelineStorage)")
        } else {
            partes.append("CoreSpotlight ocupa \(Formato.bytes(bytesFisicos)) físicos")
        }
        if let docIDs, let objetosVivos, let ratioInflado {
            let ratioTexto = ratioInflado >= 10
                ? String(format: "%.0f×", ratioInflado)
                : String(format: "%.1f×", ratioInflado)
            partes.append("\(Formato.numero(docIDs)) docIDs para \(Formato.numero(objetosVivos)) objetos vivos (\(ratioTexto))")
        }
        if !pipelinesAtascados.isEmpty {
            let etiqueta = pipelinesAtascados.count == 1 ? "pipeline atascado" : "pipelines atascados"
            partes.append("\(pipelinesAtascados.count) \(etiqueta): \(Formato.listaCorta(pipelinesAtascados, maximo: 3))")
        }

        return Estado(
            bytesFisicos: bytesFisicos,
            bytesPipeline: bytesPipeline,
            docIDs: docIDs,
            objetosVivos: objetosVivos,
            ratioInflado: ratioInflado,
            pipelinesAtascados: pipelinesAtascados,
            ahorroEstimado: ahorroEstimado,
            resumen: partes.joined(separator: " · ")
        )
    }

    /// Reconstrucción limpia y sin contraseña de `~/Library/Metadata/CoreSpotlight` (índice derivado de macOS;
    /// no borra correos, notas ni mensajes). Detiene temporalmente `corespotlightd` / `spotlightknowledged` del usuario,
    /// vacía el contenido interno de `CoreSpotlight` (validando estrictamente que la ruta real está dentro de
    /// `home/Library/Metadata/CoreSpotlight`), deja que `launchd` los relance y mide el espacio liberado.
    static func reconstruir(en home: URL = Rutas.home) -> (ok: Bool, liberado: Int64, detalle: String) {
        guard let homeRealC = realpath(home.path, nil) else {
            return (false, 0, "No se pudo resolver la carpeta de usuario.")
        }
        defer { free(homeRealC) }
        let homeReal = String(cString: homeRealC)

        let carpeta = home.appendingPathComponent("Library/Metadata/CoreSpotlight", isDirectory: true)
        let esperada = homeReal + "/Library/Metadata/CoreSpotlight"
        let uid = getuid()

        var st = stat()
        guard lstat(carpeta.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == uid,
              let realC = realpath(carpeta.path, nil) else {
            return (false, 0, "No existe ~/Library/Metadata/CoreSpotlight o no pertenece a tu usuario.")
        }
        defer { free(realC) }
        let real = String(cString: realC)

        var stReal = stat()
        guard real == esperada,
              lstat(real, &stReal) == 0,
              (stReal.st_mode & S_IFMT) == S_IFDIR,
              stReal.st_uid == uid else {
            return (false, 0, "Validación de seguridad rechazada: la ruta real de CoreSpotlight no coincide con la esperada.")
        }

        let homeUsuarioReal = Rutas.real(FileManager.default.homeDirectoryForCurrentUser)
        let homeRutasReal = Rutas.real(Rutas.home)
        let esUsuarioReal = !Rutas.casaDePrueba && homeReal == homeUsuarioReal && homeReal == homeRutasReal

        let antesDisco = esUsuarioReal ? InfoDisco.libreAhora() : 0
        let antesFisico = esUsuarioReal ? 0 : medirTamanosFisicos(en: real, pipelineRaiz: real + "/DocumentProcessing/PipelineStorage").total

        if esUsuarioReal {
            Shell.ejecutar("/usr/bin/killall", ["-TERM", "corespotlightd", "spotlightknowledged"], limite: 5)
            usleep(300_000)
        }

        let fm = FileManager.default
        guard let hijosCrudos = try? fm.contentsOfDirectory(atPath: real) else {
            return (false, 0, "No se pudo leer el contenido de ~/Library/Metadata/CoreSpotlight.")
        }

        // Priorizar primero las subcarpetas pesadas antes de que launchd relance corespotlightd.
        let prioridad: (String) -> Int = { nombre in
            if nombre == "DocumentProcessing" { return 0 }
            if nombre.hasPrefix("NSFileProtection") { return 1 }
            if nombre == "Priority" || nombre.hasPrefix("SpotlightKnowledge") { return 2 }
            return 3
        }
        let hijos = hijosCrudos.sorted { a, b in
            let (pa, pb) = (prioridad(a), prioridad(b))
            return pa != pb ? pa < pb : a < b
        }

        let prefijoPermitido = real + "/"
        var borrados = 0
        var fallos = 0

        for hijo in hijos {
            guard !hijo.isEmpty, hijo != ".", hijo != "..", !hijo.contains("/") else { continue }
            let rutaHijo = prefijoPermitido + hijo
            var stHijo = stat()
            guard lstat(rutaHijo, &stHijo) == 0 else {
                if errno != ENOENT { fallos += 1 }
                continue
            }

            if (stHijo.st_mode & S_IFMT) == S_IFLNK {
                if unlink(rutaHijo) == 0 || errno == ENOENT {
                    borrados += 1
                } else {
                    fallos += 1
                }
                continue
            }

            guard stHijo.st_uid == uid else {
                fallos += 1
                continue
            }
            guard let hijoRealC = realpath(rutaHijo, nil) else {
                if errno == ENOENT { borrados += 1 } else { fallos += 1 }
                continue
            }
            let hijoReal = String(cString: hijoRealC)
            free(hijoRealC)
            guard hijoReal.hasPrefix(prefijoPermitido) else {
                fallos += 1
                continue
            }

            do {
                try fm.removeItem(atPath: hijoReal)
                borrados += 1
            } catch {
                var stCheck = stat()
                if lstat(hijoReal, &stCheck) != 0 && errno == ENOENT {
                    borrados += 1
                    continue
                }
                if esUsuarioReal {
                    Shell.ejecutar("/usr/bin/killall", ["-TERM", "corespotlightd", "spotlightknowledged"], limite: 3)
                    usleep(150_000)
                    do {
                        try fm.removeItem(atPath: hijoReal)
                        borrados += 1
                    } catch {
                        if lstat(hijoReal, &stCheck) != 0 && errno == ENOENT {
                            borrados += 1
                        } else {
                            fallos += 1
                        }
                    }
                } else {
                    fallos += 1
                }
            }
        }

        if esUsuarioReal {
            Shell.ejecutar("/bin/launchctl", ["kickstart", "-k", "gui/\(uid)/com.apple.corespotlightd"], limite: 10)
        }

        let liberado: Int64
        if esUsuarioReal {
            let despuesDisco = Medidor.estabilizar()
            liberado = max(0, despuesDisco - antesDisco)
        } else {
            let despuesFisico = medirTamanosFisicos(en: real, pipelineRaiz: real + "/DocumentProcessing/PipelineStorage").total
            liberado = max(0, antesFisico - despuesFisico)
        }

        Historial.registrar(["corespotlight reconstruido\t\(liberado)\t\(real) (borrados=\(borrados), fallos=\(fallos))"])

        if borrados == 0 && fallos == 0 {
            return (true, 0, "CoreSpotlight ya estaba vacío; no había nada que reconstruir.")
        }
        if borrados == 0 {
            return (false, 0, "No se pudo vaciar ~/Library/Metadata/CoreSpotlight (\(fallos) \(fallos == 1 ? "elemento bloqueado" : "elementos bloqueados")).")
        }
        if fallos > 0 {
            return (false, liberado, "Reconstrucción parcial de CoreSpotlight: se vaciaron \(borrados) elementos y se liberaron \(Formato.bytes(liberado)), pero \(fallos) \(fallos == 1 ? "elemento estaba" : "elementos estaban") en uso por macOS.")
        }
        return (true, liberado, "Listo: se reconstruyó el índice derivado de CoreSpotlight (\(borrados) elementos vaciados; se liberaron \(Formato.bytes(liberado))). macOS lo regenerará limpio en segundo plano sin afectar correos, notas ni mensajes.")
    }

    // MARK: - Utilidades internas (solo lectura)

    /// Recorre `rutaReal` con `fts_open` deduplicando hardlinks por `(st_dev, st_ino)`.
    /// Usa conjuntos independientes para el total y para `PipelineStorage` para que el resultado
    /// no dependa del orden en que `fts_read` visita enlaces duros compartidos.
    private static func medirTamanosFisicos(en rutaReal: String, pipelineRaiz: String) -> (total: Int64, pipeline: Int64) {
        guard let rutaC = strdup(rutaReal) else { return (0, 0) }
        defer { free(rutaC) }
        var argumentos: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
        guard let fts = fts_open(&argumentos, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return (0, 0) }
        defer { fts_close(fts) }

        let prefijoPipeline = pipelineRaiz + "/"
        var vistosTotal = Set<Inodo>()
        var vistosPipeline = Set<Inodo>()
        var total: Int64 = 0
        var pipeline: Int64 = 0

        while let entrada = fts_read(fts) {
            guard Int32(entrada.pointee.fts_info) == FTS_F else { continue }
            let st = entrada.pointee.fts_statp.pointee
            let bloques = Int64(st.st_blocks) * 512
            let inodo = Inodo(dev: st.st_dev, ino: st.st_ino)
            if vistosTotal.insert(inodo).inserted {
                total += bloques
            }
            let rutaArchivo = String(cString: entrada.pointee.fts_path)
            if rutaArchivo.hasPrefix(prefijoPipeline) {
                if vistosPipeline.insert(inodo).inserted {
                    pipeline += bloques
                }
            }
        }
        return (total, pipeline)
    }

    /// Lee `IndexDropReports/spotlight_heartbeat_last.plist` sin seguir enlaces simbólicos.
    private static func leerHeartbeat(en rutaReal: String) -> (docIDs: Int?, objetosVivos: Int?, ratio: Double?) {
        let rutaPlist = rutaReal + "/IndexDropReports/spotlight_heartbeat_last.plist"
        var st = stat()
        guard lstat(rutaPlist, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              st.st_size < 50_000_000 else { return (nil, nil, nil) }

        let fd = open(rutaPlist, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return (nil, nil, nil) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let datos = try? handle.readToEnd(),
              let dict = try? PropertyListSerialization.propertyList(from: datos, format: nil) as? [String: Any] else {
            return (nil, nil, nil)
        }

        let docIDs = (dict["index_c_num_docids"] as? NSNumber)?.intValue
        let objetosVivos = (dict["index_c_num_object_sdb"] as? NSNumber)?.intValue
        let ratio: Double?
        if let docIDs, let objetosVivos, objetosVivos > 0 {
            ratio = Double(docIDs) / Double(objetosVivos)
        } else {
            ratio = nil
        }
        return (docIDs, objetosVivos, ratio)
    }

    /// Detecta pipelines atascados dentro de `DocumentProcessing/PipelineStorage`.
    /// Soporta tanto `PipelineStorage/<pipeline>/bookmarks.json` directo como el layout real de macOS
    /// `PipelineStorage/<pipeline>/Journals/<claseProteccion>/bookmarks.json`.
    private static func detectarPipelinesAtascados(en pipelineRaiz: String,
                                                   ahora: TimeInterval = Date().timeIntervalSince1970) -> [String] {
        var stRaiz = stat()
        guard lstat(pipelineRaiz, &stRaiz) == 0, (stRaiz.st_mode & S_IFMT) == S_IFDIR else { return [] }
        guard let hijos = try? FileManager.default.contentsOfDirectory(atPath: pipelineRaiz) else { return [] }

        let umbral24h: TimeInterval = 24 * 3600
        let umbralJournals: Int64 = 200_000_000
        var atascados: [String] = []

        for nombrePipeline in hijos.sorted() where !nombrePipeline.hasPrefix(".") {
            let dirPipeline = pipelineRaiz + "/" + nombrePipeline
            var stDir = stat()
            guard lstat(dirPipeline, &stDir) == 0, (stDir.st_mode & S_IFMT) == S_IFDIR else { continue }

            guard let rutaC = strdup(dirPipeline) else { continue }
            defer { free(rutaC) }
            var args: [UnsafeMutablePointer<CChar>?] = [rutaC, nil]
            guard let fts = fts_open(&args, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { continue }
            defer { fts_close(fts) }

            var bookmarksPorDir: [String: TimeInterval] = [:]
            var journalsPorDir: [String: InfoJournals] = [:]
            var journalsTotales: [Inodo: Int64] = [:]
            var totalCantidadJournals = 0

            while let entrada = fts_read(fts) {
                guard Int32(entrada.pointee.fts_info) == FTS_F else { continue }
                let rutaArchivo = String(cString: entrada.pointee.fts_path)
                let nombre = Rutas.nombre(rutaArchivo)
                let st = entrada.pointee.fts_statp.pointee
                let mtime = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
                let padre = Rutas.padre(rutaArchivo)

                if nombre == "bookmarks.json" {
                    bookmarksPorDir[padre] = mtime
                } else if nombre.hasPrefix("evt_") && nombre.contains("_journalAttr_") && nombre.hasSuffix(".journal") {
                    let bloques = Int64(st.st_blocks) * 512
                    let inodo = Inodo(dev: st.st_dev, ino: st.st_ino)
                    var info = journalsPorDir[padre] ?? InfoJournals()
                    info.maxMtime = max(info.maxMtime, mtime)
                    info.entradas[inodo] = bloques
                    info.cantidad += 1
                    journalsPorDir[padre] = info
                    journalsTotales[inodo] = bloques
                    totalCantidadJournals += 1
                }
            }

            guard !bookmarksPorDir.isEmpty, totalCantidadJournals > 0 else { continue }

            var estaAtascado = false

            // 1. Comparación por carpeta (bookmarks.json junto a sus propios journals).
            for (dir, bmMtime) in bookmarksPorDir {
                guard let info = journalsPorDir[dir], info.cantidad > 0 else { continue }
                if (info.maxMtime - bmMtime) > umbral24h || (info.bytes >= umbralJournals && (ahora - bmMtime) > umbral24h) {
                    estaAtascado = true
                    break
                }
            }

            // 2. Si bookmarks.json está en la raíz del pipeline y los journals en subcarpetas sin bookmark propio.
            if !estaAtascado, let bmRaiz = bookmarksPorDir[dirPipeline] {
                var maxMtimeSinBm: TimeInterval = 0
                var entradasSinBm: [Inodo: Int64] = [:]
                var cantidadSinBm = 0
                for (dir, info) in journalsPorDir where bookmarksPorDir[dir] == nil {
                    maxMtimeSinBm = max(maxMtimeSinBm, info.maxMtime)
                    cantidadSinBm += info.cantidad
                    for (inodo, bloques) in info.entradas {
                        entradasSinBm[inodo] = bloques
                    }
                }
                if cantidadSinBm > 0 {
                    let bytesSinBm = entradasSinBm.values.reduce(0, +)
                    if (maxMtimeSinBm - bmRaiz) > umbral24h || (bytesSinBm >= umbralJournals && (ahora - bmRaiz) > umbral24h) {
                        estaAtascado = true
                    }
                }
            }

            // 3. Agregado del pipeline: journals acumulados >= 200 MB y el bookmark más reciente > 24 h sin avanzar.
            if !estaAtascado, let maxBm = bookmarksPorDir.values.max() {
                let bytesTotales = journalsTotales.values.reduce(0, +)
                if bytesTotales >= umbralJournals && (ahora - maxBm) > umbral24h {
                    estaAtascado = true
                }
            }

            if estaAtascado {
                atascados.append(nombrePipeline)
            }
        }

        return atascados.sorted()
    }
}
