import Darwin
import Foundation

/// Excepciones de Máximo para cachés que conviven con instaladores y perfiles.
/// Solo se entregan a BorradoVerificado las rutas cerradas en el análisis.
enum CachesMaximo200 {
    static let idAntigravity = "com.google.antigravity"
    static let instaladores = "Instaladores ya aplicados de Antigravity"
    static let electron = "Caché independiente de Electron de OpenBot"
    static let crx = Rutas.enHome("Library/Application Support/BraveSoftware/Brave-Browser/component_crx_cache")
    static let perfilMCP = Rutas.enHome(".cache/chrome-devtools-mcp/chrome-profile")
    static let metal = "Sombreadores Metal de Brave"
    static let tsx = "Transformaciones temporales de tsx"
    private static let usoTSX = EnUso.programas(nombre: "tsx", ejecutables: ["tsx", "npm", "npx", "bun", "bunx"])
    private static let antigravity = Rutas.enHome("Library/Caches/" + idAntigravity)

    private static func regular(_ u: URL, maximo: Int64) -> stat? {
        var s = stat()
        guard lstat(u.path, &s) == 0, s.st_uid == getuid(), s.st_nlink == 1, s.st_mode & S_IFMT == S_IFREG,
              s.st_flags & UInt32(SF_DATALESS) == 0, s.st_size > 0, s.st_size <= maximo,
              Rutas.real(u) == u.path else { return nil }
        return s
    }

    static func directorio(_ u: URL) -> Bool {
        var s = stat()
        return lstat(u.path, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR && s.st_uid == getuid()
            && Rutas.real(u) == u.path
    }

    static func reservarInstaladores(_ carpeta: URL) -> Bool {
        guard carpeta.lastPathComponent == idAntigravity else { return false }
        var s = stat()
        return ["update.zip", "pending"].contains { lstat(carpeta.path + "/" + $0, &s) == 0 || errno != ENOENT }
    }

    /// Solo leer el plist, incluso si es binario. No se extrae nada en el disco.
    private static func infoDelZIP(_ zip: URL) -> [String: Any]? {
        let proceso = Process(), salida = Pipe()
        proceso.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proceso.arguments = ["-p", zip.path, "Antigravity.app/Contents/Info.plist"]
        proceso.environment = ["LC_ALL": "C"]
        proceso.currentDirectoryURL = URL(fileURLWithPath: "/")
        proceso.standardInput = FileHandle.nullDevice
        proceso.standardError = FileHandle.nullDevice
        proceso.standardOutput = salida
        guard (try? proceso.run()) != nil else { return nil }
        let entrada = salida.fileHandleForReading
        let limite = 512 * 1024
        var datos = Data()
        let espera = DispatchWorkItem { if proceso.isRunning { proceso.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: espera)
        defer { espera.cancel() }
        do {
            while datos.count <= limite, let trozo = try entrada.read(upToCount: 16_384), !trozo.isEmpty {
                datos.append(trozo)
            }
        } catch { datos.removeAll() }
        try? entrada.close()
        proceso.waitUntilExit()
        guard proceso.terminationStatus == 0, datos.count <= limite else { return nil }
        return (try? PropertyListSerialization.propertyList(from: datos, options: [], format: nil)) as? [String: Any]
    }

    static func actualizacion(_ carpeta: URL, procesos p: Procesos) -> Elemento? {
        guard carpeta.path == antigravity.path, let raiz = Rutas.raizDelSistema else { return nil }
        let app = URL(fileURLWithPath: raiz + "/Applications/Antigravity.app")
        return verificarInstaladores(carpeta, app: app, procesos: p) {
            FirmaDeCodigo.equipo($0) == "EQHXZ8M8AV" && FirmaDeCodigo.comprobar($0) == .valida
        }
    }

    static func verificarInstaladores(_ carpeta: URL, app: URL, procesos p: Procesos,
                                       firmaValida: (String) -> Bool) -> Elemento? {
        let zip = carpeta.appendingPathComponent("update.zip")
        let pendiente = carpeta.appendingPathComponent("pending")
        let copia = pendiente.appendingPathComponent("Antigravity.zip")
        let info = pendiente.appendingPathComponent("update-info.json")
        guard carpeta.lastPathComponent == idAntigravity, directorio(carpeta), directorio(pendiente),
              p.fiable, p.usando(carpeta.path) == nil,
              p.actualizadorEnMarcha(id: idAntigravity, ruta: app.path) == nil,
              let archivos = try? FileManager.default.contentsOfDirectory(atPath: pendiente.path),
              Set(archivos) == ["Antigravity.zip", "update-info.json"],
              let a = regular(zip, maximo: 1_000_000_000), let b = regular(copia, maximo: 1_000_000_000),
              a.st_size == b.st_size, a.st_ino != b.st_ino,
              let c = regular(info, maximo: 65_536), let datos = try? Data(contentsOf: info),
              let metadata = (try? JSONSerialization.jsonObject(with: datos)) as? [String: Any],
              metadata["fileName"] as? String == copia.lastPathComponent,
              let contenido = infoDelZIP(zip), contenido["CFBundleIdentifier"] as? String == idAntigravity,
              let version = contenido["CFBundleShortVersionString"] as? String, !version.isEmpty,
              let build = contenido["CFBundleVersion"] as? String, !build.isEmpty,
              Rutas.real(app) == app.path, let instalada = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              instalada["CFBundleIdentifier"] as? String == idAntigravity,
              instalada["CFBundleShortVersionString"] as? String == version,
              instalada["CFBundleVersion"] as? String == build, firmaValida(app.path),
              let huella = Huella.sha256(zip), Huella.sha256(copia) == huella else { return nil }
        let tamanos = [a, b, c].map { Int64($0.st_blocks) * 512 }
        return Elemento(nombre: instaladores,
            detalle: "Dos descargas idénticas de Antigravity \(version) y el registro de actualización correspondiente.",
            consecuencia: "Se conserva la aplicación instalada y su perfil. Una actualización posterior puede volver a descargar el instalador.",
            rutas: [zip, copia, info], tamanosRutas: tamanos, categoria: .cachesApps, riesgo: .seguro, seleccionado: true,
            motivos: [.bien("checkmark.circle.fill", "Versión instalada", "Coinciden el identificador, la versión y la compilación. Se verificaron la firma de Google y las dos huellas SHA-256.")],
            enUso: .app(nombre: "Antigravity", claves: [idAntigravity, "Antigravity"]), dueno: "Antigravity", nivel: .maximo)
    }

    /// Chromium utiliza el SHA-256 de cada paquete como nombre. Un fichero
    /// desconocido o a medio descargar deja fuera todo el grupo.
    static func crxVerificados(_ carpeta: URL) -> Bool {
        guard directorio(carpeta), carpeta.lastPathComponent == "component_crx_cache",
              let lista = try? FileManager.default.contentsOfDirectory(atPath: carpeta.path),
              lista.count <= 256, lista.contains(where: { $0 != "metadata.json" }) else { return false }
        var restantes: Int64 = 1_000_000_000
        for nombre in lista {
            let archivo = carpeta.appendingPathComponent(nombre)
            if nombre == "metadata.json" {
                guard regular(archivo, maximo: 2_000_000) != nil,
                      let datos = try? Data(contentsOf: archivo),
                      (try? JSONSerialization.jsonObject(with: datos)) is [String: Any] else { return false }
                continue
            }
            guard nombre.range(of: #"^[0-9a-f]{64}\z"#, options: .regularExpression) != nil,
                  let s = regular(archivo, maximo: restantes), Huella.sha256(archivo) == nombre else { return false }
            restantes -= s.st_size
        }
        return true
    }

    /// El índice de Chromium también detecta estas carpetas. En Brave se
    /// separan los CRX y se excluyen el almacenamiento de sitios y sus workers.
    static func admiteInterna(_ ruta: String) -> Bool {
        let raiz = Rutas.padre(crx.path) + "/"
        guard ruta.hasPrefix(raiz) else { return true }
        let partes = ruta.dropFirst(raiz.count).split(separator: "/")
        guard partes.count == 1 || (partes.count == 2 && (partes[0] == "Default" ||
            partes[0].range(of: #"^Profile [0-9]+\z"#, options: .regularExpression) != nil)) else { return false }
        return ["Cache", "Code Cache", "GPUCache", "ShaderCache", "GrShaderCache", "GraphiteDawnCache",
                "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache", "GPUPersistentCache"].contains(Rutas.nombre(ruta))
    }

    static func adblockMCP() -> Elemento? {
        let carpeta = perfilMCP.appendingPathComponent("Default/adblock_cache")
        guard directorio(carpeta) else { return nil }
        return Elemento(nombre: "Filtros compilados del perfil de pruebas de Brave",
            detalle: "Solo adblock_cache del perfil de chrome-devtools-mcp.",
            consecuencia: "Brave recompilará los filtros. Se conservan las sesiones y el resto del perfil.",
            rutas: [carpeta], categoria: .cachesApps, riesgo: .seguro, seleccionado: true,
            motivos: [.bien("arrow.triangle.2.circlepath", "Se regenera", "Se conservan las listas originales.")],
            enUso: .rutas(nombre: "Chrome DevTools MCP", raiz: perfilMCP.path), dueno: "Brave Browser", nivel: .maximo)
    }

    static func metalBrave(_ raiz: URL) -> Elemento? {
        let carpeta = raiz.appendingPathComponent("com.apple.metal")
        guard raiz.lastPathComponent == "com.brave.Browser.helper", directorio(carpeta) else { return nil }
        return Elemento(nombre: metal, detalle: "Programas gráficos compilados por Brave en la caché de macOS.",
            consecuencia: "Brave los compilará de nuevo al dibujar las páginas.",
            rutas: [carpeta], categoria: .sistema, riesgo: .seguro, seleccionado: true,
            motivos: [.bien("arrow.triangle.2.circlepath", "Se regenera", "Solo se retira la caché de Metal con Brave cerrado.")],
            enUso: .app(nombre: "Brave Browser", claves: ["com.brave.Browser", "Brave Browser"]), dueno: "Brave Browser", nivel: .maximo)
    }

    static func tsxVerificado(_ carpeta: URL, procesos p: Procesos) -> Elemento? {
        guard carpeta.lastPathComponent == "tsx-\(getuid())", directorio(carpeta), p.fiable, p.usando(carpeta.path) == nil,
              p.quienUsa(usoTSX) == nil, !p.lineas.contains(where: { $0.contains("/tsx/") || $0.contains("/.bin/tsx") }),
              let lista = try? FileManager.default.contentsOfDirectory(atPath: carpeta.path),
              !lista.isEmpty, lista.count <= 50_000 else { return nil }
        let patron = try! NSRegularExpression(pattern: #"^[0-9]{1,12}-[a-f0-9]{32,64}\z"#)
        for n in lista {
            guard patron.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil,
                  regular(carpeta.appendingPathComponent(n), maximo: 128_000_000) != nil else { return nil }
        }
        return Elemento(nombre: tsx, detalle: "Archivos de JavaScript generados temporalmente por tsx para tu usuario.",
            consecuencia: "La próxima ejecución volverá a transformar el código. Tus programas instalados se conservan.",
            rutas: [carpeta], categoria: .sistema, riesgo: .seguro, seleccionado: true,
            motivos: [.bien("hammer.fill", "Se reconstruye", "Se reconocen solo archivos de caché y se comprueba que tsx no esté trabajando.")],
            enUso: usoTSX, dueno: "tsx", nivel: .maximo)
    }

    static func reconoce(_ el: Elemento) -> Bool {
        guard el.accion == .borrar else { return false }
        return [instaladores, tsx, metal, electron].contains(el.nombre) || GananciasLocales.reconoce(el)
            || el.rutas.contains(where: { $0.path == crx.path || $0.path == antigravity.path })
    }

    static func permite(_ el: Elemento, procesos p: Procesos, maximo: Bool) -> Bool {
        guard reconoce(el) else { return true }
        guard p.fiable, p.abiertos.leidos, !el.rutas.isEmpty, p.quienUsa(el) == nil else { return false }
        if el.rutas.contains(where: { $0.path == antigravity.path }) { return !reservarInstaladores(antigravity) }
        guard maximo, el.marcable, !el.desmarcadoAMano, el.riesgo == .seguro, el.nivel == .maximo else { return false }
        if GananciasLocales.reconoce(el) { return GananciasLocales.vigente(el, procesos: p) }
        switch el.nombre {
        case instaladores:
            guard let actual = actualizacion(antigravity, procesos: p) else { return false }
            return actual.rutas == el.rutas && actual.enUso == el.enUso
        case metal, tsx:
            let esMetal = el.nombre == metal
            guard let base = Rutas.temporalesDelSistema.first(where: { $0.hasSuffix(esMetal ? "/C" : "/T") }) else { return false }
            let dir = URL(fileURLWithPath: base).appendingPathComponent(esMetal ? "com.brave.Browser.helper" : "tsx-\(getuid())")
            guard let actual = esMetal ? metalBrave(dir) : tsxVerificado(dir, procesos: p) else { return false }
            return actual.rutas == el.rutas && actual.enUso == el.enUso
        case electron:
            return CacheElectronAPFS.esCache(el) && !el.soloEnConjuntoAPFS
        default:
            return el.rutas == [crx] && p.appAbierta(["com.brave.Browser", "Brave Browser"]) == nil && crxVerificados(crx)
        }
    }
}
