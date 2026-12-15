import Darwin
import Foundation

extension Elemento {
    /// La preferencia de conservar las instalaciones se aplica también cuando
    /// no hay grupos compartidos aptos para compresión.
    var retiraDependenciasNode: Bool {
        guard accion == .borrar || enPapeleraMaximo else { return false }
        return rutas.contains { $0.standardizedFileURL.pathComponents.contains { $0.lowercased() == "node_modules" } }
    }
}

extension Escaner {
    func cachesBunMaximo(_ c: Contexto) -> [Elemento] {
        let modulos = c.indice.artefactos.filter { $0.tipo == .node }.map(\.ruta)
        // El índice ya ha medido estas raíces y descontará las referencias
        // todavía vivas en node_modules mediante Indice.liberables(de:asignados:).
        return c.indice.carpetas.keys.filter(CacheBun.esRuta).sorted().compactMap { ruta in
            guard let info = c.indice.info(ruta), info.bytes >= minimo,
                  !c.indice.conEntradasProtegidas.contains(ruta), !c.indice.tieneSinLeer(ruta) else { return nil }
            let url = URL(fileURLWithPath: ruta)
            let sensibles = c.indice.sensibles(dentro: [url]).map(\.ruta)
            guard let el = CacheBun.elemento(ruta, modulos: modulos, sensibles: sensibles,
                                            bytes: info.bytes, ultimo: info.masReciente) else { return nil }
            c.memoria.copias.formUnion(el.copiasExigidas.map(\.de))
            return el
        }
    }
}

enum CacheBun {
    struct Verificacion: Hashable, Sendable {
        fileprivate let ruta: String
        fileprivate let proyecto: String?
        fileprivate let modulos: [String]
        fileprivate let copias: [CopiaExigida]
    }

    private static let global = Rutas.enHome(".bun/install/cache").path
    private static let uso = EnUso.programas(nombre: "Bun", ejecutables: ["bun", "bunx", "bun-debug"])

    /// No se buscan carpetas de nombre parecido a lo largo de todo el disco.
    /// Debe haber una estructura local conocida y marcadores de instalación.
    static func raizLocal(_ ruta: String) -> String? {
        let raiz: String
        if ruta.hasSuffix("/.bun/install/cache") {
            raiz = String(ruta.dropLast("/.bun/install/cache".count))
        } else if ruta.hasSuffix("/bun-cache") {
            let padre = Rutas.padre(ruta)
            let salida = padre.hasSuffix("/.openbot-build") ? padre : Rutas.padre(padre)
            guard salida.hasSuffix("/.openbot-build") else { return nil }
            raiz = Rutas.padre(salida)
        } else { return nil }
        guard raiz.hasPrefix(Rutas.home.path + "/"), !Evaluador.pareceRespaldo(raiz),
              !raiz.hasPrefix(Rutas.home.path + "/Library/"),
              !raiz.split(separator: "/").contains(where: { $0 == "node_modules" || $0 == ".git" || $0.hasSuffix(".app") })
        else { return nil }
        return raiz
    }

    static func esRuta(_ ruta: String) -> Bool { ruta == global || raizLocal(ruta) != nil }

    static func contieneCache(_ salida: String) -> Bool {
        let gestor = FileManager.default
        if gestor.fileExists(atPath: salida + "/bun-cache") { return true }
        guard let hijos = try? gestor.contentsOfDirectory(atPath: salida) else { return true }
        return hijos.contains { gestor.fileExists(atPath: salida + "/" + $0 + "/bun-cache") }
    }

    private static func propio(_ ruta: String, tipo: mode_t, hasta: Date) -> Bool {
        var s = stat()
        guard lstat(ruta, &s) == 0, s.st_mode & S_IFMT == tipo, s.st_uid == getuid(),
              s.st_flags & UInt32(SF_DATALESS | SF_IMMUTABLE | UF_IMMUTABLE) == 0,
              tipo != S_IFREG || (s.st_nlink == 1 && s.st_size > 0) else { return false }
        let t = s.st_ctimespec
        return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9 <= hasta.timeIntervalSince1970
    }

    private static func almacenLocal(_ cache: String, proyecto: String, hasta: Date) -> Bool {
        guard propio(proyecto + "/package.json", tipo: S_IFREG, hasta: hasta),
              ["bun.lock", "bun.lockb"].contains(where: { propio(proyecto + "/" + $0, tipo: S_IFREG, hasta: hasta) })
        else { return false }

        // Bun guarda índices de versiones con enlaces y los paquetes en
        // nombre@versión@@@1. También puede incluir el registro y parches.
        var cantidad = 0
        func comprobar(_ raiz: String, ambito: Bool) -> Bool {
            guard let hijos = try? FileManager.default.contentsOfDirectory(atPath: raiz),
                  hijos.count < 50_000 else { return false }
            for nombre in hijos {
                let p = raiz + "/" + nombre
                if !ambito && nombre.hasSuffix(".npm") && nombre.range(
                    of: #"^[0-9a-f]{1,16}(-[0-9a-f]{1,16})?\.npm\z"#, options: .regularExpression) != nil {
                    guard propio(p, tipo: S_IFREG, hasta: hasta) else { return false }
                    continue
                }
                guard !nombre.hasPrefix("."), propio(p, tipo: S_IFDIR, hasta: hasta) else { return false }
                if nombre.hasPrefix("@") && !ambito {
                    guard comprobar(p, ambito: true) else { return false }
                } else if nombre.contains("@") {
                    guard nombre.contains("@@@1"), propio(p + "/package.json", tipo: S_IFREG, hasta: hasta)
                    else { return false }
                    cantidad += 1
                } else {
                    guard let links = try? FileManager.default.contentsOfDirectory(atPath: p),
                          links.allSatisfy({ propio(p + "/" + $0, tipo: S_IFLNK, hasta: hasta) }) else { return false }
                }
            }
            return true
        }
        return comprobar(cache, ambito: false) && cantidad > 0
    }

    /// El índice sigue identificando certificados. Solo puede retirarse una
    /// muestra del paquete si la instalación conserva su copia byte por byte.
    private static func copia(_ ruta: String, cache: String, proyecto: String) -> CopiaExigida? {
        guard ruta.hasPrefix(cache + "/"), ["pem", "key"].contains((ruta as NSString).pathExtension.lowercased())
        else { return nil }
        var partes = ruta.dropFirst(cache.count + 1).split(separator: "/").map(String.init)
        let i = partes.first?.hasPrefix("@") == true ? 1 : 0
        guard partes.count > i + 1, partes[i].contains("@@@1"), let separador = partes[i].firstIndex(of: "@"),
              separador > partes[i].startIndex else { return nil }
        partes[i] = String(partes[i][..<separador])
        let destino = proyecto + "/node_modules/" + partes.joined(separator: "/")
        guard Rutas.real(URL(fileURLWithPath: ruta)) == ruta, Rutas.real(URL(fileURLWithPath: destino)) == destino,
              propio(ruta, tipo: S_IFREG, hasta: .distantFuture), propio(destino, tipo: S_IFREG, hasta: .distantFuture),
              let estado = Compresor.EstadoArchivo(ruta: ruta), estado.tamano <= 1_000_000,
              let huella = Huella.sha256(URL(fileURLWithPath: ruta)) else { return nil }
        let copia = CopiaExigida(ruta: destino, de: ruta, tamano: estado.tamano, huella: huella)
        return copia.sigueIgual ? copia : nil
    }

    /// No seguir enlaces del proyecto, ni las referencias internas de la propia
    /// caché. Se comprueban los destinos directos, relativos y encadenados.
    private static func independiente(_ raiz: String, de cache: String) -> Bool {
        guard let base = strdup(raiz) else { return false }
        defer { free(base) }
        var args: [UnsafeMutablePointer<CChar>?] = [base, nil]
        guard let fts = fts_open(&args, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return false }
        defer { fts_close(fts) }
        let clave = cache.lowercased()
        func apunta(_ ruta: String) -> Bool {
            let p = ruta.lowercased()
            return p == clave || p.hasPrefix(clave + "/")
        }
        while true {
            errno = 0
            guard let e = fts_read(fts) else { return errno == 0 }
            switch Int32(e.pointee.fts_info) {
            case FTS_D:
                if String(cString: e.pointee.fts_path) == cache { fts_set(fts, e, FTS_SKIP) }
            case FTS_SL, FTS_SLNONE:
                let p = String(cString: e.pointee.fts_path)
                guard let destino = try? FileManager.default.destinationOfSymbolicLink(atPath: p) else { return false }
                let url = URL(fileURLWithPath: destino.hasPrefix("/") ? destino : Rutas.padre(p) + "/" + destino)
                if apunta(url.standardizedFileURL.path) || apunta(Rutas.real(url)) { return false }
            case FTS_ERR, FTS_NS, FTS_DNR, FTS_DC: return false
            default: break
            }
        }
    }

    private static func valida(_ v: Verificacion, hasta: Date) -> Bool {
        let ruta = v.ruta
        let url = URL(fileURLWithPath: ruta)
        guard propio(ruta, tipo: S_IFDIR, hasta: hasta), Rutas.real(url) == ruta, Seguridad.sePuedeBorrar(url)
        else { return false }
        if let raiz = v.proyecto {
            guard raizLocal(ruta) == raiz, almacenLocal(ruta, proyecto: raiz, hasta: hasta),
                  independiente(raiz, de: ruta) else { return false }
        } else {
            guard ruta == global else { return false }
            for dir in v.modulos + [Rutas.enHome(".bun/bin").path, Rutas.enHome(".bun/install/global").path] {
                var s = stat()
                if lstat(dir, &s) != 0 && errno == ENOENT { continue }
                guard independiente(dir, de: ruta) else { return false }
            }
        }
        return v.copias.allSatisfy { $0.sigueIgual && Rutas.real(URL(fileURLWithPath: $0.ruta)) == $0.ruta }
    }

    static func elemento(_ ruta: String, modulos: [String], sensibles: [String], bytes: Int64, ultimo: Int) -> Elemento? {
        guard esRuta(ruta) else { return nil }
        let raiz = raizLocal(ruta)
        let copias = sensibles.compactMap { p in raiz.flatMap { copia(p, cache: ruta, proyecto: $0) } }
        guard copias.count == sensibles.count else { return nil }
        let v = Verificacion(ruta: ruta, proyecto: raiz, modulos: raiz == nil ? modulos : [], copias: copias)
        guard valida(v, hasta: .distantFuture) else { return nil }
        let fecha = Date(timeIntervalSince1970: TimeInterval(ultimo))
        return Elemento(nombre: raiz.map { "Caché local de Bun · " + Rutas.nombre($0) } ?? "Caché de Bun",
                        detalle: "Paquetes descargados por Bun. Se descuentan los bloques que comparten con las instalaciones.",
                        consecuencia: "Se conserva node_modules. Bun puede volver a descargar los paquetes al instalar o actualizar.",
                        rutas: [URL(fileURLWithPath: ruta)], ultimoUso: fecha, categoria: .desarrollo,
                        riesgo: .seguro, seleccionado: true, enUso: uso, dueno: "Bun",
                        nivel: raiz == nil ? .normal : .maximo, costes: [.descarga(bytes: bytes)],
                        cambioAnalizado: fecha, copiasExigidas: copias, verificacionBun: v)
    }

    static func reconoce(_ el: Elemento) -> Bool {
        el.verificacionBun != nil || (el.accion == .borrar && el.rutas.contains { esRuta($0.path) })
    }

    static func permite(_ el: Elemento, maximo: Bool, procesos: Procesos) -> Bool {
        guard reconoce(el) else { return true }
        guard let v = el.verificacionBun, el.accion == .borrar, el.categoria == .desarrollo,
              el.rutas.map(\.path) == [v.ruta], el.copiasExigidas == v.copias, el.enUso == uso,
              el.cambioAnalizado != nil, procesos.fiable, procesos.quienUsa(el) == nil,
              procesos.usando(v.ruta) == nil else { return false }
        if let raiz = v.proyecto {
            guard maximo, el.nivel == .maximo, el.riesgo == .seguro, el.marcable,
                  procesos.quienUsa(.proyecto(nombre: "Bun", raiz: raiz)) == nil else { return false }
        }
        return valida(v, hasta: el.creadoParaAnalisis)
    }
}
