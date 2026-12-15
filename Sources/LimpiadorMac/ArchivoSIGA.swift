import CryptoKit
import Darwin
import Foundation

/// Una sustitución explícita de sesiones de prueba. Nunca forma parte del borrado ordinario.
/// El plan identifica el árbol analizado. No se amplía si aparecen otras sesiones.
enum ArchivoSIGA {
    /// Localizar el archivo y la guía juntos permite volver a encontrarlos tras reiniciar
    /// la app. Solo se revelan en Finder. El nombre por sí solo no acredita su integridad.
    struct Copia: Sendable {
        let archivo: URL
        let guia: URL
    }

    static func copias(en descargas: URL) -> [Copia] {
        guard Rutas.real(descargas) == descargas.path else { return [] }
        func propio(_ url: URL, tipo: mode_t) -> Bool {
            guard let e = Estado(ruta: url.path), e.modo & S_IFMT == tipo, e.dueno == getuid(),
                  e.modo & 0o077 == 0, e.banderas & UInt32(SF_DATALESS) == 0 else { return false }
            return tipo == S_IFDIR || (e.enlaces == 1 && e.tamano > 0)
        }
        return Rutas.hijos(descargas).compactMap { entrada -> Copia? in
            let nombre = entrada.lastPathComponent
            guard nombre.hasPrefix("SIGA-pruebas-") else { return nil }
            let guia: URL
            let archivo: URL
            if nombre.range(of: #"^SIGA-pruebas-[0-9]{4}-[0-9]{2}-[0-9]{2}\.tar\.zst\z"#, options: .regularExpression) != nil {
                archivo = entrada
                let fecha = nombre.dropFirst("SIGA-pruebas-".count).prefix(10)
                guia = descargas.appendingPathComponent("SIGA-restaurar-\(fecha).txt")
            } else {
                guard nombre.range(of: #"^SIGA-pruebas-[A-F0-9]{8}-[A-F0-9]{3}\z"#, options: .regularExpression) != nil,
                      propio(entrada, tipo: S_IFDIR),
                      let existente = ["tar.zst", "tar.gz"].map({ entrada.appendingPathComponent(nombre + "." + $0) })
                        .first(where: { propio($0, tipo: S_IFREG) }) else { return nil }
                archivo = existente
                guia = entrada.appendingPathComponent("Restaurar-SIGA.txt")
            }
            guard propio(archivo, tipo: S_IFREG), propio(guia, tipo: S_IFREG) else { return nil }
            return Copia(archivo: archivo, guia: guia)
        }.sorted { $0.archivo.lastPathComponent < $1.archivo.lastPathComponent }
    }

    struct Plan: Hashable, Sendable {
        let raices: [String]
        let archivos: Int
        let bases: Int
        /// Techo de bloques privados observado, antes de pagar el espacio del archivo.
        let bytes: Int64
        var formato: String { compresor == gzip ? "tar.gz" : "tar.zst" }
        fileprivate let compresor: String
        fileprivate let sellos: [String]
    }

    struct Resultado: Sendable {
        let archivo: URL
        let guia: URL
        let ahorro: Int64
        let aviso: String?
    }

    private struct Fallo: LocalizedError {
        let mensaje: String
        init(_ mensaje: String) { self.mensaje = mensaje }
        var errorDescription: String? { mensaje }
    }

    private static let cambio = Fallo("Las pruebas SIGA cambiaron, están en uso o no se pueden comprobar. Vuelve a analizar.")
    private static let distinto = Fallo("La restauración de SIGA no coincide con el original. Se conservan las pruebas.")
    private static let fm = FileManager.default
    private static let gzip = "/usr/bin/gzip"
    private static let tar = "/usr/bin/tar"
    private static let inventario = "INVENTARIO-SIGA.json"
    private static let espera: TimeInterval = 7200
    private static let maxEntradas = 180_000
    private static let maxBytes: Int64 = 8 * 1024 * 1024 * 1024
    private typealias Estado = Compresor.EstadoArchivo

    private static var compresor: String {
        Rutas.homebrew.map { $0 + "/bin/zstd" }.first(where: fm.isExecutableFile(atPath:)) ?? gzip
    }

    private static var control: String? {
        Rutas.homebrew.flatMap { [$0 + "/opt/postgresql@16/bin/pg_controldata", $0 + "/bin/pg_controldata"] }
            .first(where: fm.isExecutableFile(atPath:))
    }

    static var postgresDisponible: Bool { control != nil }

    private static func comprobarCancelacion(_ cancelado: () -> Bool) throws {
        if cancelado() { throw Fallo("Archivado de SIGA cancelado.") }
    }

    private static func libre(_ ruta: String, _ procesos: Procesos) -> Bool {
        procesos.fiable && procesos.usando(ruta) == nil
            && procesos.quienUsa(.proyecto(nombre: "Pruebas de SIGA", raiz: ruta)) == nil
    }

    /// Solo se admiten estructuras de pruebas reconocibles dentro de una sesión de SIGA.
    /// No basta un prefijo, ni siquiera si la carpeta lleva meses sin uso.
    private struct Arbol {
        var entradas = [String: Estado]()
        var archivos = 0
        var bytes: Int64 = 0
        var logicos: Int64 = 0
        var bases = Set<String>()
        var sello = ""

        func reconoce(_ n: String) -> Bool {
            func archivo(_ nombre: String) -> Bool {
                guard let e = entradas[n + "/" + nombre] else { return false }
                return e.esRegular && e.tamano > 0
            }
            func directorio(_ nombre: String) -> Bool {
                guard let e = entradas[n + "/" + nombre] else { return false }
                return e.modo & S_IFMT == S_IFDIR
            }
            if n == "siga_graphics" {
                return archivo("compare.py") && archivo("test-image.log") && directorio("native-png")
            }
            if n == "siga_recon_verify" {
                return archivo("make_destinations.py") && directorio("navigation-previews") && directorio("self-test")
            }
            if !bases.isEmpty { return true }
            if n == "siga_semantic" { return archivo("venv/pyvenv.cfg") }
            if n == "siga_recon" {
                return entradas.keys.contains { $0.hasPrefix(n + "/python/") && $0.hasSuffix(".dist-info/RECORD") }
            }
            if n.hasPrefix("siga-tools.") {
                return archivo("maven.sha512") && entradas.keys.contains { $0.hasPrefix(n + "/apache-maven-") && $0.hasSuffix("/bin/mvn") }
            }
            if archivo("pom.xml") && archivo("maven.log") { return true }
            for base in ["", "project/"] {
                if archivo(base + "backend/pom.xml"),
                   directorio(base + "backend/src") || directorio(base + "backend/target") { return true }
                if archivo(base + "frontend/package.json"), archivo(base + "frontend/package-lock.json"),
                   directorio(base + "frontend/tests"), directorio(base + "backend/src") { return true }
            }
            return false
        }
    }

    static func analizar(_ raices: [String], procesos: Procesos, ahora: Date = Date(),
                         cancelado: () -> Bool = { false }) -> Plan? {
        guard procesos.fiable else { return nil }
        var elegidas = [String](), sellos = [String]()
        var archivos = 0, bases = 0, total = 0
        var privados: Int64 = 0, logicos: Int64 = 0
        for ruta in Set(raices.filter(OptimizacionSIGA.reservada)).sorted().prefix(256) {
            if cancelado() { return nil }
            let n = Rutas.nombre(ruta)
            guard ruta == Rutas.tmp + "/" + n,
                  OptimizacionSIGA.sesion(n) || n == "siga_graphics" || n == "siga_recon_verify",
                  libre(ruta, procesos),
                  let a = try? leer(Rutas.tmp, n, hasta: ahora.addingTimeInterval(-espera), medir: true,
                                    cancelado: cancelado), a.reconoce(n),
                  total + a.entradas.count <= maxEntradas, logicos + a.logicos <= maxBytes else { continue }
            elegidas.append(ruta)
            sellos.append(a.sello)
            archivos += a.archivos
            bases += a.bases.count
            total += a.entradas.count
            privados += a.bytes
            logicos += a.logicos
        }
        guard !elegidas.isEmpty, privados > 0, !cancelado() else { return nil }
        return Plan(raices: elegidas, archivos: archivos, bases: bases, bytes: privados,
                    compresor: compresor, sellos: sellos)
    }

    /// Recorre solo carpetas físicas del usuario, sin seguir enlaces simbólicos ni cruzar montajes.
    private static func leer(_ base: String, _ nombre: String, hasta: Date? = nil,
                             medir: Bool = false, cancelado: () -> Bool) throws -> Arbol {
        guard let padre = Estado(ruta: base), padre.modo & S_IFMT == S_IFDIR else { throw cambio }
        var a = Arbol(), pila = [nombre], huella = SHA256()
        while let rel = pila.popLast() {
            if a.entradas.count % 128 == 0 { try comprobarCancelacion(cancelado) }
            let p = base + "/" + rel
            guard a.entradas.count < maxEntradas, p.utf8.count < Int(MAXPATHLEN),
                  let e = Estado(ruta: p), e.dispositivo == padre.dispositivo,
                  e.dueno == getuid(), e.banderas & Clonador.banderasProhibidas == 0,
                  a.entradas.updateValue(e, forKey: rel) == nil else { throw cambio }
            if let hasta {
                guard Double(max(e.modificado.s, e.cambiado.s)) + 1 <= hasta.timeIntervalSince1970 else { throw cambio }
            }
            let ultimo = Rutas.nombre(rel)
            guard ultimo != "postmaster.pid", ultimo != ".git", ultimo != ".ssh", ultimo != ".gnupg" else { throw cambio }
            switch e.modo & S_IFMT {
            case S_IFDIR:
                guard e.modo & 0o022 == 0, access(p, R_OK | W_OK | X_OK) == 0,
                      Rutas.real(URL(fileURLWithPath: p)) == p else { throw cambio }
                let hijos = try fm.contentsOfDirectory(atPath: p)
                guard hijos.count + pila.count + a.entradas.count <= maxEntradas,
                      ultimo != "pg_tblspc" || hijos.isEmpty else { throw cambio }
                for hijo in hijos.sorted().reversed() {
                    guard !hijo.hasPrefix("._"), !hijo.contains("\n"), !hijo.contains("\r"),
                          !hijo.contains("\u{fffd}") else { throw cambio }
                    pila.append(rel + "/" + hijo)
                }
            case S_IFREG:
                guard e.enlaces == 1, e.modo & 0o6000 == 0, e.tamano >= 0,
                      e.tamano <= maxBytes - a.logicos else { throw cambio }
                if ultimo.hasSuffix(".pid"), e.tamano > 1024 || Procesos.numeroVivo(enArchivo: p) != nil { throw cambio }
                a.logicos += e.tamano
                a.archivos += 1
                if medir, e.banderas & UInt32(UF_COMPRESSED) == 0, let info = Privado.consultar(p) {
                    a.bytes += min(e.ocupa, info.privado)
                }
                if ultimo == "PG_VERSION" {
                    let dir = Rutas.padre(rel)
                    // Los subdirectorios base/<oid> también contienen su propio PG_VERSION.
                    if Rutas.nombre(Rutas.padre(dir)) != "base" || UInt64(Rutas.nombre(dir)) == nil {
                        a.bases.insert(dir)
                    }
                } else if rel.hasSuffix("/global/pg_control") {
                    a.bases.insert(Rutas.padre(Rutas.padre(rel)))
                }
            case S_IFLNK:
                guard rel != nombre, e.enlaces == 1,
                      !["pg", "data", "pg_wal", "pg_tblspc", "PG_VERSION", "pg_control"].contains(ultimo) else { throw cambio }
            default: throw cambio
            }
            if medir {
                // El tiempo de acceso puede cambiar al leer. El de cambio detecta incluso un mtime restaurado.
                let datos = "\(rel)\0\(e.dispositivo) \(e.inodo) \(e.tamano) \(e.modo) \(e.enlaces) \(e.grupo) \(e.banderas) "
                    + "\(e.modificado.s).\(e.modificado.ns) \(e.cambiado.s).\(e.cambiado.ns)\n"
                huella.update(data: Data(datos.utf8))
            }
        }
        guard let raiz = a.entradas[nombre], raiz.modo & S_IFMT == S_IFDIR else { throw cambio }
        a.sello = Data(huella.finalize()).base64EncodedString()
        if !a.bases.isEmpty { try comprobarPostgres(base, a) }
        return a
    }

    private static func comprobarPostgres(_ base: String, _ a: Arbol) throws {
        guard let programa = control else { throw Fallo("Hace falta pg_controldata de PostgreSQL 16 para archivar estas pruebas.") }
        let version = Shell.ejecutar(programa, ["--version"], limite: 5)
        guard version.estado == 0, version.salida.contains("(PostgreSQL) 16.") else { throw cambio }
        for dir in a.bases {
            let ruta = base + "/" + dir
            guard ["pg", "data"].contains(Rutas.nombre(dir)),
                  let marca = a.entradas[dir + "/PG_VERSION"], marca.esRegular, marca.tamano <= 5,
                  (try? String(contentsOfFile: ruta + "/PG_VERSION", encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)) == "16",
                  a.entradas[dir + "/global/pg_control"]?.esRegular == true,
                  ["pg_tblspc", "pg_wal", "base"].allSatisfy({ n in
                      guard let estado = a.entradas[dir + "/" + n] else { return false }
                      return estado.modo & S_IFMT == S_IFDIR
                  }),
                  !a.entradas.contains(where: { $0.key.hasPrefix(dir + "/") && $0.value.modo & S_IFMT == S_IFLNK })
            else { throw cambio }
            let datos = Shell.ejecutar("/usr/bin/env", ["LC_ALL=C", programa, ruta], limite: 10)
            guard datos.estado == 0, datos.salida.split(separator: "\n").contains(where: {
                $0.hasPrefix("Database cluster state:") &&
                    $0.dropFirst("Database cluster state:".count).trimmingCharacters(in: .whitespaces) == "shut down"
            }) else { throw Fallo("PostgreSQL no confirma un cierre correcto. Se conserva la sesión.") }
        }
    }

    /// El manifiesto también conserva los valores que macOS puede normalizar durante la extracción.
    private struct Registro: Encodable {
        let modo: UInt16
        let uid: uid_t
        let gid: gid_t
        let banderas: UInt32
        let modificado: Int
        let nanosegundos: Int
        let sha256: String?
        let enlace: Data?
        let atributos: [String: Data]
        let acl: String

        init(_ p: String, _ e: Estado) throws {
            modo = e.modo
            uid = e.dueno
            gid = e.grupo
            banderas = e.banderas & ~UInt32(UF_COMPRESSED)
            modificado = e.modificado.s
            nanosegundos = e.modificado.ns
            if e.esRegular {
                guard let h = Huella.sha256(URL(fileURLWithPath: p)) else { throw cambio }
                sha256 = h
            } else { sha256 = nil }
            if e.modo & S_IFMT == S_IFLNK {
                var b = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                let n = readlink(p, &b, b.count)
                guard n > 0, n < b.count else { throw cambio }
                enlace = Data(b.prefix(n).map { UInt8(bitPattern: $0) })
            } else { enlace = nil }
            guard let a = Compresor.atributos(p), a.values.reduce(0, { $0 + $1.count }) < 262_144 else { throw cambio }
            atributos = a.filter { !Compresor.delSistema.contains($0.key) }.mapValues { Data($0) }
            if let lista = acl_get_link_np(p, ACL_TYPE_EXTENDED) {
                defer { acl_free(UnsafeMutableRawPointer(lista)) }
                guard let txt = acl_to_text(lista, nil) else { throw cambio }
                defer { acl_free(UnsafeMutableRawPointer(txt)) }
                acl = String(cString: txt)
            } else {
                guard errno == ENOENT else { throw cambio }
                acl = ""
            }
            guard let actual = Estado(ruta: p), e.sinCambios(desde: actual) else { throw cambio }
        }

        func coincide(_ otro: Registro, grupoHeredado: gid_t) -> Bool {
            guard uid == otro.uid, modo == otro.modo, gid == otro.gid || otro.gid == grupoHeredado,
                  banderas == otro.banderas, acl == otro.acl, sha256 == otro.sha256, enlace == otro.enlace,
                  modificado == otro.modificado, nanosegundos == otro.nanosegundos,
                  atributos.keys == otro.atributos.keys else { return false }
            for (k, a) in atributos where a != otro.atributos[k] {
                // La fecha y la aplicación del atributo de cuarentena se normalizan. No se pueden perder las marcas.
                guard k == "com.apple.quarantine", let b = otro.atributos[k],
                      a.contains(59), b.contains(59), a.prefix(while: { $0 != 59 }) == b.prefix(while: { $0 != 59 })
                else { return false }
            }
            return true
        }
    }

    private static func carpeta(_ base: String, _ nombre: String) throws -> String {
        let p = base + "/" + nombre
        guard mkdir(p, 0o700) == 0 else { throw Fallo("No se pudo crear la carpeta privada de SIGA en Descargas.") }
        return p
    }

    private static func crear(_ p: String) throws -> FileHandle {
        let fd = open(p, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Fallo("No se pudo crear un archivo privado para las pruebas.") }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func escribir(_ datos: Data, en p: String) throws {
        let h = try crear(p)
        defer { try? h.close() }
        try h.write(contentsOf: datos)
        try h.synchronize()
    }

    /// Dos procesos con argumentos independientes y entorno limpio. Si alguno falla, no hay sustitución.
    private static func ejecutar(_ ordenes: [(String, [String])], en base: String, salida: String? = nil,
                                 cancelado: () -> Bool) throws {
        let tubo = Pipe()
        let archivo = try salida.map(crear)
        defer { try? archivo?.close() }
        var activos = [Process]()
        defer {
            for p in activos where p.isRunning { p.terminate() }
            for p in activos { p.waitUntilExit() }
        }
        for i in ordenes.indices.reversed() {
            try comprobarCancelacion(cancelado)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ordenes[i].0)
            p.arguments = ordenes[i].1
            p.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
            p.currentDirectoryURL = URL(fileURLWithPath: base, isDirectory: true)
            p.standardError = FileHandle.nullDevice
            if i == 0 { p.standardInput = FileHandle.nullDevice } else { p.standardInput = tubo }
            if i == ordenes.count - 1 { p.standardOutput = archivo ?? FileHandle.nullDevice }
            else { p.standardOutput = tubo }
            try p.run()
            activos.append(p)
        }
        let inicio = ProcessInfo.processInfo.systemUptime
        while activos.contains(where: \.isRunning) {
            try comprobarCancelacion(cancelado)
            guard ProcessInfo.processInfo.systemUptime - inicio < 1800 else { throw Fallo("Se agotó el tiempo para archivar SIGA.") }
            usleep(50_000)
        }
        guard activos.allSatisfy({ $0.terminationReason == .exit && $0.terminationStatus == 0 }) else {
            throw Fallo("Falló la compresión o extracción de SIGA. Se mantienen los originales.")
        }
        try archivo?.synchronize()
    }

    private static func empaquetar(_ plan: Plan, datos: [String: Registro], trabajo: String,
                                   archivo: String, restaurada: String, cancelado: () -> Bool) throws {
        // Las carpetas van primero. Agrupar los archivos por el final de la ruta acerca los ficheros
        // homólogos de distintas sesiones para que Zstandard encuentre sus coincidencias.
        let directorios = datos.filter { $0.value.modo & S_IFMT == S_IFDIR }.keys.sorted()
        let otros = datos.filter { $0.value.modo & S_IFMT != S_IFDIR }.keys.map {
            ($0, $0.split(separator: "/").reversed().joined(separator: "/"))
        }.sorted { $0.1 < $1.1 }
        var lista = Data()
        for p in directorios + otros.map(\.0) {
            lista.append(contentsOf: p.utf8)
            lista.append(0)
        }
        let manifiesto = try JSONEncoder().encode(datos)
        try escribir(lista, en: trabajo + "/lista")
        try escribir(manifiesto, en: trabajo + "/" + inventario)
        // bsdtar aplica -C antes de procesar -T. Anexar el inventario por separado evita mezclar bases.
        try ejecutar([(tar, ["--format", "pax", "-cf", "-", inventario])], en: trabajo,
                     salida: trabajo + "/indice.tar", cancelado: cancelado)
        let comp = plan.compresor
        let comprimir = comp == gzip ? ["-6", "-c"] : ["-q", "-6", "--single-thread", "--long=27", "--check", "-c"]
        let descomprimir = comp == gzip ? ["-d", "-c", archivo] : ["-q", "-d", "--long=27", "-c", archivo]
        try ejecutar([(tar, ["--format", "pax", "--mac-metadata", "--xattrs", "-cf", "-", "--no-recursion",
                             "--null", "-T", trabajo + "/lista", "@" + trabajo + "/indice.tar"]),
                      (comp, comprimir)], en: Rutas.tmp, salida: archivo, cancelado: cancelado)
        try ejecutar([(comp, descomprimir), (tar, ["--mac-metadata", "--xattrs", "-xpf", "-"])],
                     en: restaurada, cancelado: cancelado)
        let rutas = try fm.contentsOfDirectory(atPath: restaurada)
        guard Set(rutas) == Set(plan.raices.map(Rutas.nombre) + [inventario]),
              let idx = Estado(ruta: restaurada + "/" + inventario), idx.esRegular,
              try Data(contentsOf: URL(fileURLWithPath: restaurada + "/" + inventario)) == manifiesto else { throw distinto }
    }

    private static func instrucciones(_ plan: Plan, carpeta: String, archivo: String, hash: String) -> Data {
        let opciones = plan.compresor == gzip ? "-d -c" : "-q -d --long=27 -c"
        let texto = """
        SIGA · Recuperar \(plan.raices.count) sesiones archivadas de \(Rutas.tmp)

        Conserva este archivo privado. Se comprobaron \(plan.archivos) archivos por SHA-256
        y \(plan.bases) clústeres de PostgreSQL 16 apagados, sin arrancarlos.
        El archivo incluye \(inventario) con permisos, grupos, huellas, destinos de enlaces
        y atributos originales. macOS puede asignar el grupo de destino y normalizar la cuarentena.
        Los enlaces conservan su destino. Los datos externos a la sesión no están en esta copia.
        Antes de usar una base o ejecutar pruebas, revisa su configuración y sus rutas.

        Con esta carpeta en Descargas, pega el bloque completo en Terminal con zsh.
        Verificará la huella y usará una carpeta nueva, sin sobrescribir proyectos.

        (
          set -euo pipefail
          umask 077
          archivo="$HOME/Downloads/\(carpeta)/\(archivo)"
          esperado="\(hash)"
          obtenido="$(/usr/bin/shasum -a 256 "$archivo" | /usr/bin/awk '{print $1}')"
          if [[ "$obtenido" != "$esperado" ]]
          then
            echo "La huella difiere de la original. Se detuvo la extracción."
            exit 1
          fi
          destino="$(/usr/bin/mktemp -d "$HOME/Downloads/SIGA-restaurada.XXXXXXXX")"
          unset COPYFILE_DISABLE
          \(plan.compresor) \(opciones) "$archivo" | /usr/bin/tar --mac-metadata --xattrs -xpf - -C "$destino"
          echo "Recuperado en $destino"
        )
        """
        return Data(texto.utf8)
    }

    static func ejecutar(_ plan: Plan, cancelado: () -> Bool = { false },
                         progreso: (String) -> Void = { _ in }) throws -> Resultado {
        try archivar(plan, descargas: Rutas.enHome("Downloads").path, ahora: Date(),
                     captura: Procesos.capturar, cancelado: cancelado, progreso: progreso)
    }

    #if DEBUG
    static func probar(_ plan: Plan, destino: URL, ahora: Date, cancelado: () -> Bool = { false },
                       progreso: (String) -> Void = { _ in }) throws -> Resultado {
        try archivar(plan, descargas: destino.path, ahora: ahora, captura: { Procesos() },
                     cancelado: cancelado, progreso: progreso)
    }
    #endif

    private static func archivar(_ plan: Plan, descargas: String, ahora: Date, captura: () -> Procesos,
                                 cancelado: () -> Bool, progreso: (String) -> Void) throws -> Resultado {
        try comprobarCancelacion(cancelado)
        guard plan.compresor == compresor, !plan.raices.isEmpty,
              let d = Estado(ruta: descargas), d.dueno == getuid(), d.modo & S_IFMT == S_IFDIR,
              d.modo & 0o022 == 0, d.dispositivo == Estado(ruta: Rutas.tmp)?.dispositivo,
              Rutas.real(URL(fileURLWithPath: descargas)) == descargas else {
            throw Fallo("Comprueba Descargas y el compresor elegido. Vuelve a analizar SIGA.")
        }
        progreso("Verificando el contenido y la actividad de las pruebas de SIGA…")
        let procesos = captura()
        var estados = [String: Estado](), datos = [String: Registro](), recuentos = [String: Int]()
        var privados: Int64 = 0, logicos: Int64 = 0
        let nombres = plan.raices.map(Rutas.nombre)
        for (i, nombre) in nombres.enumerated() {
            guard libre(plan.raices[i], procesos) else { throw cambio }
            let a = try leer(Rutas.tmp, nombre, hasta: ahora.addingTimeInterval(-espera), medir: true, cancelado: cancelado)
            guard a.sello == plan.sellos[i], a.reconoce(nombre) else { throw cambio }
            privados += a.bytes
            logicos += a.logicos
            recuentos[nombre] = a.entradas.count
            for (rel, estado) in a.entradas {
                try comprobarCancelacion(cancelado)
                estados[rel] = estado
                datos[rel] = try Registro(Rutas.tmp + "/" + rel, estado)
            }
        }
        var volumen = statfs()
        guard statfs(descargas, &volumen) == 0,
              Int64(volumen.f_bavail) * Int64(volumen.f_bsize) > 2 * logicos + Int64(datos.count) * 8192 + 128_000_000
        else { throw Fallo("No hay espacio temporal suficiente para comprobar la restauración de SIGA.") }

        let id = "SIGA-pruebas-" + String(UUID().uuidString.prefix(12))
        let destino = try carpeta(descargas, id)
        let archivo = URL(fileURLWithPath: destino + "/" + id + "." + plan.formato)
        let guia = URL(fileURLWithPath: destino + "/Restaurar-SIGA.txt")
        let trabajo = try carpeta(destino, ".verificacion")
        let rescate = destino + "/Originales-pendientes"
        var publicado = false
        defer {
            // Los originales nunca se mueven al árbol que se retira automáticamente.
            try? fm.removeItem(atPath: trabajo)
            if !publicado { _ = unlink(archivo.path); _ = unlink(guia.path) }
            _ = rmdir(rescate)
            _ = rmdir(destino)
        }
        let restaurada = try carpeta(trabajo, "restaurada")
        progreso("Comprimiendo SIGA y extrayendo una copia de prueba…")
        try empaquetar(plan, datos: datos, trabajo: trabajo, archivo: archivo.path, restaurada: restaurada, cancelado: cancelado)
        guard let copia = Estado(ruta: archivo.path), copia.esRegular, copia.modo & 0o077 == 0,
              let hash = Huella.sha256(archivo), let grupo = Estado(ruta: restaurada)?.grupo else { throw distinto }
        progreso("Cotejando archivos, enlaces y bases de la copia de SIGA…")
        var comprobados = 0
        for n in nombres {
            let a = try leer(restaurada, n, cancelado: cancelado)
            for (rel, estado) in a.entradas {
                try comprobarCancelacion(cancelado)
                let r = try Registro(restaurada + "/" + rel, estado)
                guard datos[rel]?.coincide(r, grupoHeredado: grupo) == true else { throw distinto }
                comprobados += 1
            }
        }
        guard comprobados == estados.count else { throw distinto }
        let texto = instrucciones(plan, carpeta: id, archivo: archivo.lastPathComponent, hash: hash)
        try escribir(texto, en: guia.path)
        let ahorro = min(plan.bytes, privados) - copia.ocupa - (Estado(ruta: guia.path)?.ocupa ?? 8192)
        guard ahorro > 0 else { throw Fallo("El archivo de SIGA ocuparía tanto como los bloques recuperables. Se conservan las pruebas.") }
        try fm.removeItem(atPath: restaurada)
        try comprobarCancelacion(cancelado)
        progreso("Comprobando de nuevo las pruebas antes de sustituir los originales…")
        let antes = captura()
        guard plan.raices.allSatisfy({ libre($0, antes) }) else { throw cambio }
        _ = try carpeta(destino, "Originales-pendientes")
        var movidos = [String]()
        do {
            for n in nombres {
                try comprobarCancelacion(cancelado)
                let origen = Rutas.tmp + "/" + n
                guard let e = Estado(ruta: origen), estados[n]?.sinCambios(desde: e) == true,
                      renamex_np(origen, rescate + "/" + n, UInt32(RENAME_EXCL)) == 0 else { throw cambio }
                movidos.append(n)
            }
            progreso("Confirmando la integridad de la copia definitiva de SIGA…")
            for n in nombres {
                let a = try leer(rescate, n, cancelado: cancelado)
                for (rel, e) in a.entradas {
                    guard let original = estados[rel],
                          original.sinCambios(desde: e) || (rel == n && original.mismoContenido(que: e)
                            && original.modo == e.modo && original.grupo == e.grupo && original.banderas == e.banderas)
                    else { throw cambio }
                }
                guard a.entradas.count == recuentos[n] else { throw cambio }
            }
            let final = captura()
            guard libre(rescate, final), plan.raices.allSatisfy({ libre($0, final) && Estado(ruta: $0) == nil }),
                  let guardado = Estado(ruta: archivo.path), copia.sinCambios(desde: guardado),
                  try Data(contentsOf: guia) == texto, Huella.sha256(archivo) == hash else { throw cambio }
            try comprobarCancelacion(cancelado)
        } catch {
            for n in movidos.reversed() {
                if renamex_np(rescate + "/" + n, Rutas.tmp + "/" + n, UInt32(RENAME_EXCL)) != 0 { publicado = true }
            }
            if publicado { throw Fallo("Se conservaron originales sin sobrescribir rutas nuevas en \(rescate).") }
            throw error
        }
        publicado = true
        // Punto de confirmación. Retirar únicamente las entradas comprobadas, de hijos a padres.
        // Un archivo nuevo o distinto siempre se deja en Originales-pendientes.
        let completo = retirar(estados, de: rescate)
        let aviso = completo ? nil : "Se conservaron entradas pendientes en \(rescate)."
        return Resultado(archivo: archivo, guia: guia, ahorro: completo ? ahorro : 0, aviso: aviso)
    }

    private static func retirar(_ estados: [String: Estado], de base: String) -> Bool {
        for rel in estados.keys.sorted(by: >) {
            let padre = open(Rutas.padre(base + "/" + rel), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard padre >= 0 else { return false }
            defer { close(padre) }
            let nombre = Rutas.nombre(rel)
            var s = stat()
            guard let inicial = estados[rel], fstatat(padre, nombre, &s, AT_SYMLINK_NOFOLLOW) == 0,
                  s.st_ino == inicial.inodo, s.st_dev == inicial.dispositivo else { return false }
            let carpeta = inicial.modo & S_IFMT == S_IFDIR
            guard carpeta || inicial.sinCambios(desde: Estado(s)),
                  unlinkat(padre, nombre, carpeta ? AT_REMOVEDIR : 0) == 0 else { return false }
        }
        return rmdir(base) == 0
    }
}
