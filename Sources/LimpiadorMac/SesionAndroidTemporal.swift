import CryptoKit
import Darwin
import Foundation
import zlib
#if canImport(FoundationXML)
import FoundationXML
#endif

extension Escaner {
    /// nil deja actuar a la regla general de /tmp. Una sesión reconocida nunca se ofrece entera.
    func temporalesAndroid(en ruta: String, _ c: Contexto) -> [Elemento]? {
        guard SesionAndroidTemporal.reservada(ruta) else { return nil }
        let resultado = SesionAndroidTemporal.analizar(ruta, procesos: c.procesos)
        if let aviso = resultado.aviso {
            let bytes = c.indice.bytes(de: URL(fileURLWithPath: ruta))
            if bytes >= minimo {
                c.indice.notas.append(NotaGrande(categoria: .sistema, titulo: aviso.titulo,
                    texto: aviso.texto, ruta: ruta, bytes: bytes))
            }
        }
        return resultado.elemento.map { [$0] } ?? []
    }
}

enum SesionAndroidTemporal {
    static let tituloActivo = "Prueba de Android en curso"
    static let tituloReciente = "Prueba de Android en espera"
    private static let identificador = "Prueba temporal de Android"
    private static let espera: TimeInterval = 2 * 3600

    /// Proteger desde que se crea la sesión. El nombre de la tarea cambia y algunos
    /// agentes tardan en crear el AVD o el proyecto. Detectarla no autoriza a limpiarla.
    private enum Estructura { case incompleta, completa, dudosa }
    private static func estructura(_ ruta: String) -> Estructura? {
        guard Rutas.padre(ruta) == Rutas.tmp, directorio(ruta) else { return nil }
        var presentes = Set<String>()
        var dudosa = false
        for nombre in ["sdk", "gradle", "avd", "project"] {
            var s = stat()
            guard lstat(ruta + "/" + nombre, &s) == 0 else {
                if errno != ENOENT { dudosa = true }
                continue
            }
            presentes.insert(nombre)
            if s.st_mode & S_IFMT != S_IFDIR || s.st_uid != getuid() { dudosa = true }
        }
        guard presentes.contains("sdk") || presentes.contains("avd")
                || (presentes.contains("gradle") && presentes.contains("project")) else { return nil }
        guard !dudosa, Rutas.real(URL(fileURLWithPath: ruta)) == ruta else { return .dudosa }
        guard presentes.count == 4,
              Rutas.nombre(ruta).range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\.[A-Za-z0-9]{6,16}\z"#,
                                       options: .regularExpression) != nil else { return .incompleta }
        return .completa
    }

    /// Tampoco devolver al clasificador general una raíz con enlaces o permisos dudosos.
    static func reservada(_ ruta: String) -> Bool {
        estructura(ruta) != nil
    }

    static func esRaiz(_ ruta: String) -> Bool {
        guard let estado = estructura(ruta) else { return false }
        return estado != .dudosa
    }

    static func estructuraDeCompresion(_ raiz: String) -> Bool {
        guard estructura(raiz) == .completa,
              let marca = texto(raiz + "/gradle/caches/CACHEDIR.TAG") else { return false }
        return marca.hasPrefix("Signature: 8a477f597d28d172789f06886806bc55") && marca.contains("Gradle")
    }

    /// Comprobar una vez por sesión, no por biblioteca. Esta decisión solo permite
    /// estudiar bibliotecas generadas y no autoriza retirar ningún archivo.
    static func permiteComprimirBibliotecas(_ raiz: String, procesos: Procesos) -> Bool {
        guard procesos.fiable, !procesos.gradleCompilando, procesos.avds.isEmpty,
              estructuraDeCompresion(raiz),
              procesos.quienUsa(.carpetaTemporal(nombre: identificador, raiz: raiz)) == nil,
              procesos.quienUsa(.proyecto(nombre: identificador, raiz: raiz)) == nil,
              let cambio = ultimoCambio(raiz) else { return false }
        return Date().timeIntervalSince(cambio) >= espera
    }

    private static func directorio(_ ruta: String) -> Bool {
        var s = stat()
        return lstat(ruta, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR && s.st_uid == getuid()
    }

    static func esDeSesion(_ el: Elemento) -> Bool {
        guard case .carpetaTemporal(let nombre, _) = el.enUso else { return false }
        return nombre == identificador
    }

    /// Mismo control por sesión para el plan y la ejecución. No incorporar ninguna ruta al limpiar.
    static func sigueValido(_ el: Elemento, procesos: Procesos, ahora: Date = Date()) -> Bool {
        guard esDeSesion(el) else { return true }
        guard case .carpetaTemporal(_, let raiz) = el.enUso, esRaiz(raiz),
              el.accion == .borrar, !el.rutas.isEmpty,
              let actual = analizar(raiz, procesos: procesos, ahora: ahora).elemento,
              let cambio = actual.cambioAnalizado, cambio <= el.creadoParaAnalisis else { return false }
        return Set(el.rutas.map(\.path)).isSubset(of: Set(actual.rutas.map(\.path)))
    }

    typealias Resultado = (elemento: Elemento?, aviso: (titulo: String, texto: String)?)

    static func analizar(_ raiz: String, procesos: Procesos, ahora: Date = Date()) -> Resultado {
        let incierta: Resultado = (nil, (tituloReciente,
            "Faltan datos para confirmar que sea seguro limpiar esta sesión. Se conserva completa."))
        guard procesos.fiable, let estado = estructura(raiz), estado != .dudosa else { return incierta }
        let uso = EnUso.carpetaTemporal(nombre: identificador, raiz: raiz)
        if procesos.usando(raiz) != nil || procesos.quienUsa(.proyecto(nombre: identificador, raiz: raiz)) != nil {
            return (nil, (tituloActivo,
                "Una tarea usa este entorno temporal. Puede liberar espacio al terminar. La sesión no se incluye en el ahorro."))
        }
        guard estado == .completa, let cambio = ultimoCambio(raiz) else { return incierta }
        guard ahora.timeIntervalSince(cambio) >= espera else {
            let hora = cambio.addingTimeInterval(espera).formatted(date: .omitted, time: .shortened)
            return (nil, (tituloReciente, "Si sigue inactiva, vuelve a analizar a partir de las \(hora). Se exigen dos horas sin cambios en toda la sesión."))
        }

        let paquetes = instaladores(raiz)
        let cache = cachesGradle(raiz)
        let rutas = (paquetes + cache).map { URL(fileURLWithPath: $0) }
        guard !rutas.isEmpty else {
            return (nil, (tituloReciente, "No se encontraron instaladores ni cachés verificables. Se conserva el entorno completo."))
        }
        guard rutas.allSatisfy(Seguridad.sePuedeBorrar) else { return incierta }
        let material = [paquetes.isEmpty ? nil : "instaladores ZIP ya extraídos",
                        cache.isEmpty ? nil : "cachés de compilación de Gradle"].compactMap { $0 }
        var costes: [Coste] = []
        if !paquetes.isEmpty { costes.append(.descarga(bytes: paquetes.reduce(0) { $0 + tamano($1) })) }
        if !cache.isEmpty { costes.append(.recompilacion(proyecto: "la prueba de Android")) }
        return (Elemento(nombre: "Archivos regenerables de una prueba de Android",
            detalle: "\(Rutas.nombre(raiz)) contiene \(Formato.lista(material)).",
            consecuencia: "La siguiente prueba puede tener que descargar paquetes o recompilar. Se conservan el proyecto, sus resultados, el SDK instalado y el dispositivo virtual.",
            rutas: rutas, ultimoUso: cambio, categoria: .sistema, riesgo: .seguro, seleccionado: true,
            motivos: [.bien("clock.fill", "Prueba inactiva", "Al menos dos horas sin cambios en la sesión. Antes de limpiar se vuelve a verificar cada candidato.")],
            enUso: uso, dueno: "Android", nivel: .maximo, costes: costes, cambioAnalizado: cambio), nil)
    }

    /// El índice no refleja todos los cambios de permisos, sustituciones o archivos con mtime restaurado.
    /// Recorrer sin seguir enlaces. Un montaje, una ruta ilegible o una sesión demasiado grande la excluyen.
    static func ultimoCambio(_ raiz: String) -> Date? {
        var temporal = stat()
        guard lstat(Rutas.tmp, &temporal) == 0, let base = strdup(raiz) else { return nil }
        defer { free(base) }
        var args: [UnsafeMutablePointer<CChar>?] = [base, nil]
        guard let fts = fts_open(&args, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { return nil }
        defer { fts_close(fts) }
        var ultimo: TimeInterval = 0
        var vistos = 0
        while true {
            errno = 0
            guard let e = fts_read(fts) else { return errno == 0 && ultimo > 0 ? Date(timeIntervalSince1970: ultimo) : nil }
            let tipo = Int32(e.pointee.fts_info)
            if tipo == FTS_DP { continue }
            vistos += 1
            guard vistos <= 250_000, tipo == FTS_F || tipo == FTS_D || tipo == FTS_SL else { return nil }
            let s = e.pointee.fts_statp.pointee
            guard s.st_dev == temporal.st_dev, s.st_uid == getuid(), s.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            if e.pointee.fts_level == 0 && s.st_mode & 0o022 != 0 { return nil }
            if tipo == FTS_F && String(cString: e.pointee.fts_path).hasSuffix(".pid") { return nil }
            for t in [s.st_mtimespec, s.st_ctimespec] {
                ultimo = max(ultimo, Double(t.tv_sec) + Double(t.tv_nsec) / 1e9)
            }
        }
    }

    // Archivos de control y descargas. O_NOFOLLOW_ANY también descarta un cambio de un padre por un enlace.
    private static func conArchivo<T>(_ ruta: String, maximo: Int64 = .max, _ leer: (FileHandle, Int64) throws -> T?) -> T? {
        let fd = open(ruta, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let archivo = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? archivo.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_uid == getuid(), s.st_nlink == 1,
              s.st_size > 0, s.st_size <= maximo else { return nil }
        return try? leer(archivo, s.st_size)
    }

    private static func tamano(_ ruta: String) -> Int64 {
        conArchivo(ruta) { _, total in total } ?? 0
    }

    private static func texto(_ ruta: String, maximo: Int64 = 16_384) -> String? {
        conArchivo(ruta, maximo: maximo) { archivo, total in
            guard let data = try archivo.read(upToCount: Int(total)), data.count == total else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    /// SHA-1 es el identificador de descarga que usa el catálogo del SDK en disco. No se instala ni ejecuta el ZIP.
    private static func sha1ZIP(_ ruta: String) -> String? {
        conArchivo(ruta, maximo: 4_000_000_000) { archivo, total in
            var hash = Insecure.SHA1()
            var leidos = 0
            while leidos < total {
                guard let datos = try archivo.read(upToCount: 1_048_576), !datos.isEmpty else { return nil }
                if leidos == 0 && !datos.starts(with: [0x50, 0x4b, 3, 4]) { return nil }
                leidos += datos.count
                hash.update(data: datos)
            }
            guard leidos == total else { return nil }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    /// La ruta en disco se obtiene del directorio y se cruza con el catálogo.
    /// Un XML nunca puede indicar que abramos una ruta absoluta ni otro archivo del usuario.
    private struct Componente {
        let testigo: String
        let nombreZIP: String
        var alias: String? = nil

        static func reconocer(_ id: String, imagen: Bool) -> Self? {
            if imagen {
                guard id.range(of: #"^system-images;android-[0-9]+;[a-z0-9_-]+;(arm64-v8a|x86_64)\z"#,
                               options: .regularExpression) != nil else { return nil }
                return Self(testigo: "system.img", nombreZIP: #"^(arm64-v8a|x86_64)-[0-9]+_r[0-9]+\.zip\z"#, alias: "system.zip")
            }
            if id == "emulator" {
                return Self(testigo: "emulator", nombreZIP: #"^emulator-darwin(_aarch64|_x64)?-[0-9]+\.zip\z"#, alias: "emulator.zip")
            }
            if id == "platform-tools" {
                return Self(testigo: "adb", nombreZIP: #"^platform-tools_r[0-9]+(\.[0-9]+){0,2}-darwin\.zip\z"#)
            }
            if id.range(of: #"^platforms;android-[0-9]+\z"#, options: .regularExpression) != nil {
                return Self(testigo: "android.jar", nombreZIP: #"^platform-[0-9]+_r[0-9]+\.zip\z"#)
            }
            if id.range(of: #"^build-tools;[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil {
                return Self(testigo: "aapt2", nombreZIP: #"^build-tools_r[0-9]+(\.[0-9]+){0,2}_macosx\.zip\z"#)
            }
            return nil
        }
    }

    private static func instaladores(_ raiz: String) -> [String] {
        guard let nombres = try? FileManager.default.contentsOfDirectory(atPath: raiz) else { return [] }
        let zips = Set(nombres.filter { $0.hasSuffix(".zip") && $0.utf8.count <= 128 })
        guard !zips.isEmpty else { return [] }
        var sumas = [String: Set<String>]()
        for imagen in [false, true] {
            let archivo = raiz + (imagen ? "/sysimgs.xml" : "/repository.xml")
            guard let xml = texto(archivo, maximo: 2_000_000), !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
                  let catalogo = try? XMLDocument(xmlString: xml, options: .nodeLoadExternalEntitiesNever),
                  let paquetes = catalogo.rootElement()?.elements(forName: "remotePackage") else { continue }
            for paquete in paquetes {
                guard let id = paquete.attribute(forName: "path")?.stringValue,
                      let componente = Componente.reconocer(id, imagen: imagen),
                      let revision = paquete.elements(forName: "revision").first,
                      revision.elements(forName: "preview").isEmpty else { continue }
                let version = ["major", "minor", "micro"].compactMap { revision.elements(forName: $0).first?.stringValue }
                    .joined(separator: ".")
                let instalado = raiz + "/sdk/" + id.replacingOccurrences(of: ";", with: "/")
                guard version.range(of: #"^[0-9]+(\.[0-9]+){0,2}\z"#, options: .regularExpression) != nil,
                      let props = texto(instalado + "/source.properties")?.components(separatedBy: .newlines),
                      props.filter({ $0.hasPrefix("Pkg.Revision=") }) == ["Pkg.Revision=" + version],
                      props.filter({ $0.hasPrefix("Pkg.UserSrc=") }) == ["Pkg.UserSrc=false"],
                      tamano(instalado + "/" + componente.testigo) > 0,
                      let archivos = paquete.elements(forName: "archives").first?.elements(forName: "archive") else { continue }
                for archivo in archivos {
                    if let os = archivo.elements(forName: "host-os").first?.stringValue, os != "macosx" { continue }
                    guard let descarga = archivo.elements(forName: "complete").first,
                          let bytes = descarga.elements(forName: "size").first?.stringValue, bytes != "0",
                          let suma = descarga.elements(forName: "checksum").first,
                          suma.attribute(forName: "type")?.stringValue == "sha1",
                          let esperado = suma.stringValue, esperado.utf8.count == 40, esperado.allSatisfy(\.isHexDigit) else { continue }
                    var candidatos = [String]()
                    if let elemento = descarga.elements(forName: "url").first {
                        guard let nombre = elemento.stringValue,
                              nombre.range(of: componente.nombreZIP, options: .regularExpression) != nil else { continue }
                        candidatos.append(nombre)
                    }
                    // Las dos primeras generaciones del entorno renombraban los ZIP al descargarlos.
                    if let alias = componente.alias { candidatos.append(alias) }
                    for nombre in candidatos where zips.contains(nombre) && String(tamano(raiz + "/" + nombre)) == bytes {
                        sumas[nombre, default: []].insert(esperado.lowercased())
                    }
                }
            }
        }
        guard sumas.count <= 24 else { return [] }
        // Un catálogo repetido no debe forzar varias lecturas de archivos de gigabytes.
        return sumas.keys.sorted().compactMap { nombre in
            let ruta = raiz + "/" + nombre
            guard let esperado = sumas[nombre], let calculado = sha1ZIP(ruta), esperado.contains(calculado) else { return nil }
            return ruta
        }
    }

    /// El nombre hexadecimal no basta. Verificar gzip completo (incluye CRC y tamaño),
    /// las cabeceras tar de Gradle y su clave de compilación sin extraer archivos a disco.
    private static func entradaDeCompilacion(_ ruta: String, clave: String, versiones: Set<String>,
                                           presupuesto: inout Int) -> Bool {
        conArchivo(ruta, maximo: 32 * 1024 * 1024) { archivo, longitud in
            guard longitud > 18, longitud <= presupuesto else { return false }
            presupuesto -= Int(longitud)
            guard let datos = try archivo.read(upToCount: Int(longitud)), datos.count == longitud,
                  datos.starts(with: [0x1f, 0x8b, 8]) else { return false }
            let n = datos.suffix(4).reversed().reduce(0) { $0 * 256 + Int($1) }
            guard n >= 2560, n % 512 == 0, n <= 64 * 1024 * 1024, n <= presupuesto else { return false }
            presupuesto -= n
            var flujo = z_stream()
            guard inflateInit2_(&flujo, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
            defer { inflateEnd(&flujo) }
            var tar = [UInt8](repeating: 0, count: n + 1)
            let valido = datos.withUnsafeBytes { (origen: UnsafeRawBufferPointer) -> Bool in
                tar.withUnsafeMutableBufferPointer { destino in
                    flujo.next_in = UnsafeMutablePointer(mutating: origen.bindMemory(to: UInt8.self).baseAddress)
                    flujo.avail_in = uInt(origen.count)
                    flujo.next_out = destino.baseAddress
                    flujo.avail_out = uInt(destino.count)
                    return inflate(&flujo, Z_FINISH) == Z_STREAM_END && flujo.avail_in == 0 && flujo.avail_out == 1
                }
            }
            guard valido else { return false }
            tar.removeLast()
            return esTarDeGradle(tar, clave: clave, versiones: versiones)
        } ?? false
    }

    private static func esTarDeGradle(_ tar: [UInt8], clave: String, versiones: Set<String>) -> Bool {
        var i = 0
        var identificada = false
        var tieneSalida = false
        var pax = false
        while i + 512 <= tar.count {
            let cabecera = tar[i..<(i + 512)]
            if tar[i] == 0 {
                return tieneSalida && !pax && tar.count - i >= 1024 && tar[i...].allSatisfy { $0 == 0 }
            }
            func octal(_ campo: Range<Int>) -> Int? {
                let bytes = tar[(i + campo.lowerBound)..<(i + campo.upperBound)]
                let digitos = bytes.prefix { (48...55).contains($0) }
                guard !digitos.isEmpty, bytes.dropFirst(digitos.count).allSatisfy({ $0 == 0 || $0 == 32 }) else { return nil }
                return digitos.reduce(0) { 8 * $0 + Int($1 - 48) }
            }
            guard tar[(i + 257)..<(i + 263)].elementsEqual("ustar\0".utf8),
                  let bytes = octal(124..<136), bytes <= tar.count - i - 512,
                  let suma = octal(148..<156),
                  suma == cabecera.enumerated().reduce(0, { $0 + ((148..<156).contains($1.offset) ? 32 : Int($1.element)) }),
                  let nombre = String(bytes: cabecera.prefix(100).prefix(while: { $0 != 0 }), encoding: .utf8)
            else { return false }
            let tipo = tar[i + 156]
            let inicio = i + 512
            i = inicio + ((bytes + 511) / 512) * 512
            if tipo == 120 { // Cabecera extendida de Apache Commons Compress.
                guard !pax, (1...16_384).contains(bytes),
                      (identificada ? nombre.hasPrefix("./PaxHeaders.X/tree-") : nombre == "./PaxHeaders.X/METADATA")
                else { return false }
                pax = true
                continue
            }
            pax = false
            if !identificada {
                guard tipo == 48, nombre == "METADATA", (1...16_384).contains(bytes),
                      let texto = String(bytes: tar[inicio..<(inicio + bytes)], encoding: .utf8) else { return false }
                let lineas = texto.components(separatedBy: .newlines)
                let version = lineas.filter { $0.hasPrefix("gradleVersion=") }
                guard lineas.filter({ $0.hasPrefix("buildCacheKey=") }) == ["buildCacheKey=" + clave],
                      version.count == 1, versiones.contains(String(version[0].dropFirst("gradleVersion=".count))),
                      lineas.contains(where: { $0.hasPrefix("buildInvocationId=") && $0.count == "buildInvocationId=".count + 26 })
                else { return false }
                identificada = true
            } else {
                guard tipo == 48 || tipo == 53, nombre.hasPrefix("tree-") else { return false }
                tieneSalida = true
            }
        }
        return false
    }

    /// Solo JAR de la API, caché de tareas verificada y transformaciones de Gradle con estructura cerrada.
    /// Se dejan intactos configuración, módulos descargados, bloqueos y transformaciones de contenido mixto.
    private static func cachesGradle(_ raiz: String) -> [String] {
        let base = raiz + "/gradle/caches"
        guard directorio(base), let marca = texto(base + "/CACHEDIR.TAG"),
              marca.hasPrefix("Signature: 8a477f597d28d172789f06886806bc55"), marca.contains("Gradle") else { return [] }
        func hijos(_ ruta: String) -> [String] {
            guard directorio(ruta) else { return [] }
            return (try? FileManager.default.contentsOfDirectory(atPath: ruta)) ?? []
        }
        func esJar(_ ruta: String) -> Bool {
            conArchivo(ruta) { archivo, longitud in
                guard longitud >= 64 * 1024 else { return false }
                return try archivo.read(upToCount: 4) == Data([0x50, 0x4b, 3, 4])
            } ?? false
        }
        func marcadorVacio(_ ruta: String) -> Bool {
            var s = stat()
            return lstat(ruta, &s) == 0 && s.st_mode & S_IFMT == S_IFREG
                && s.st_uid == getuid() && s.st_nlink == 1 && s.st_size == 0
        }
        func esDexGenerado(_ carpeta: String, nombre: String) -> Bool {
            guard nombre.hasSuffix("-runtime"), !nombre.hasPrefix("."),
                  !Seguridad.nombreProtegido(nombre),
                  Set(hijos(carpeta)) == [nombre + "_dex", nombre + "_global-synthetics"] else { return false }
            let dex = carpeta + "/" + nombre + "_dex"
            let sinteticos = carpeta + "/" + nombre + "_global-synthetics"
            guard hijos(dex) == ["classes.dex"], directorio(sinteticos),
                  (try? FileManager.default.contentsOfDirectory(atPath: sinteticos)) == [] else { return false }
            return conArchivo(dex + "/classes.dex") { archivo, longitud in
                guard longitud >= 112, let firma = try archivo.read(upToCount: 8), firma.count == 8 else { return false }
                return firma.starts(with: [0x64, 0x65, 0x78, 0x0a]) && firma[7] == 0
                    && firma[4...6].allSatisfy { (48...57).contains($0) }
            } ?? false
        }
        func esTransformacion(_ carpeta: String) -> Bool {
            let entradas = Set(hijos(carpeta))
            let marcas: Set<String> = [".gradle-agent-instrumented.marker", ".gradle-instrumented-classpath.marker"]
            let presentes = entradas.intersection(marcas)
            let contenido = entradas.subtracting(marcas)
            guard contenido.count == 1, let nombre = contenido.first, !Seguridad.nombreProtegido(nombre),
                  presentes.allSatisfy({ marcadorVacio(carpeta + "/" + $0) }) else { return false }
            let archivo = carpeta + "/" + nombre
            if nombre == "instrumented" {
                let archivos = hijos(archivo)
                guard archivos.count == 1, let jar = archivos.first, !jar.hasPrefix("."),
                      jar.hasSuffix(".jar"), !Seguridad.nombreProtegido(jar) else { return false }
                return esJar(archivo + "/" + jar)
            }
            guard presentes.isEmpty else { return false }
            if nombre.hasSuffix(".jar") && !nombre.hasPrefix(".") { return esJar(archivo) }
            return esDexGenerado(archivo, nombre: nombre)
        }
        var rutas: [String] = []
        var versiones = Set<String>()
        for version in hijos(base) where version.range(of: #"^\d+\.\d+(\.\d+)?$"#, options: .regularExpression) != nil {
            let d = base + "/" + version
            guard directorio(d) else { continue }
            versiones.insert(version)
            let generado = d + "/generated-gradle-jars/gradle-api-" + version + ".jar"
            if esJar(generado) { rutas.append(generado) }
            let transformaciones = d + "/transforms"
            for hash in hijos(transformaciones) where hash.utf8.count == 32 && hash.allSatisfy(\.isHexDigit) {
                let ruta = transformaciones + "/" + hash
                guard Set(hijos(ruta)) == ["metadata.bin", "results.bin", "transformed"],
                      tamano(ruta + "/metadata.bin") > 0, tamano(ruta + "/results.bin") > 0 else { continue }
                guard esTransformacion(ruta + "/transformed") else { continue }
                rutas.append(ruta)
            }
        }
        let tareas = base + "/build-cache-1"
        if !versiones.isEmpty, directorio(tareas), marcadorVacio(tareas + "/gc.properties"),
           tamano(tareas + "/build-cache-1.lock") > 0 {
            // Cotas por sesión para no multiplicar memoria y trabajo ante entradas anómalas.
            var presupuesto = 2 * 1024 * 1024 * 1024
            let claves = hijos(tareas).filter { $0.utf8.count == 32 && $0.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            } }
            for clave in claves.sorted().prefix(4096) {
                let ruta = tareas + "/" + clave
                if entradaDeCompilacion(ruta, clave: clave, versiones: versiones, presupuesto: &presupuesto) {
                    rutas.append(ruta)
                }
            }
        }
        return rutas.sorted()
    }
}
