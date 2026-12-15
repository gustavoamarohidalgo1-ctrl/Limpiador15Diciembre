import AppKit
import Darwin
import Foundation
import SQLite3
import SwiftUI
import XCTest
@testable import LimpiadorMac

final class LimpiadorMacTests: XCTestCase {
    private var tmpDir: URL!

    override func setUpWithError() throws {
        Historial.registroActivo = false
        let base = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("limpiadormac-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tmpDir = base
    }

    override func tearDownWithError() throws {
        Historial.registroActivo = true
        if let tmpDir {
            try? FileManager.default.removeItem(at: tmpDir)
        }
    }

    // MARK: - Huella (SHA-256 & parcial)

    func testHuellaSha256YParcial() throws {
        let vacio = tmpDir.appendingPathComponent("vacio.bin")
        try Data().write(to: vacio)
        XCTAssertEqual(Huella.sha256(vacio), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(Huella.parcial(vacio, tamano: 0), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        let a = tmpDir.appendingPathComponent("a.bin")
        let b = tmpDir.appendingPathComponent("b.bin")
        let c = tmpDir.appendingPathComponent("c.bin")
        // Archivo > 4 MB para probar múltiples lecturas de bloque y salida limpia en EOF.
        let grande = Data(repeating: 0x5A, count: 4_500_000)
        var distinto = grande
        distinto[2_000_000] = 0x5B
        try grande.write(to: a)
        try grande.write(to: b)
        try distinto.write(to: c)

        let ha = Huella.sha256(a)
        let hb = Huella.sha256(b)
        let hc = Huella.sha256(c)
        XCTAssertNotNil(ha)
        XCTAssertEqual(ha, hb)
        XCTAssertNotEqual(ha, hc)

        XCTAssertEqual(Huella.parcial(a, tamano: Int64(grande.count)), Huella.parcial(b, tamano: Int64(grande.count)))
    }

    // MARK: - Seguridad (protección recursiva y Homebrew)

    func testSeguridadRutasProtegidas() throws {
        let home = Rutas.home.path
        // Correo protegido salvo RemoteContentURLCache
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Mail/V10/INBOX.mbox/msg.emlx")))
        XCTAssertTrue(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Mail/V10/MailData/RemoteContentURLCache/img.png")))

        // Mensajes, iCloud, CloudStorage, Fotos y Cuentas protegidos recursivamente
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Messages/chat.db")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Mobile Documents/com~apple~CloudDocs/doc.pdf")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/CloudStorage/OneDrive/doc.pdf")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Photos/Libraries/x.db")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Accounts/Accounts4.sqlite")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Pictures/Photos Library.photoslibrary/database/Photos.sqlite")))

        // Carpetas de llaves y git en cualquier profundidad (incluso como sufijo exacto)
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Respaldos/.ssh")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Respaldos/.gnupg")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Proyecto/.git")))

        // Secretos y keystores sueltos
        for secreto in ["release.jks", "app.keystore", "cert.p12", "key.pfx", "AuthKey.p8", "vault.kdbx", "id_rsa", "id_ed25519", ".netrc", ".env", ".env.production"] {
            XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Downloads/\(secreto)")), "Debió bloquear \(secreto)")
        }

        // Temporal propio en /private/tmp sí se puede borrar
        let seguro = tmpDir.appendingPathComponent("cache.tmp")
        try Data("ok".utf8).write(to: seguro)
        XCTAssertTrue(Seguridad.sePuedeBorrar(seguro))

        // sePuedeModificar rechaza /System/Library
        XCTAssertFalse(Seguridad.sePuedeModificar(URL(fileURLWithPath: "/System/Library/CoreServices")))
        // Si /opt/homebrew/Cellar existe y pertenece al usuario actual, debe permitirse modificar (compresión APFS)
        var st = stat()
        if lstat("/opt/homebrew/Cellar", &st) == 0 && st.st_uid == getuid() {
            XCTAssertTrue(Seguridad.sePuedeModificar(URL(fileURLWithPath: "/opt/homebrew/Cellar")))
        }
    }

    // MARK: - Enlaces simbólicos rotos en Limpiador

    func testBorradoDeEnlaceRoto() throws {
        let enlace = tmpDir.appendingPathComponent("comando-roto")
        try FileManager.default.createSymbolicLink(atPath: enlace.path, withDestinationPath: tmpDir.path + "/no-existe-jamas")
        var st = stat()
        XCTAssertEqual(lstat(enlace.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)
        XCTAssertTrue(Seguridad.sePuedeBorrar(enlace))

        let el = Elemento(
            nombre: "Enlace roto de prueba",
            detalle: "Enlace de prueba",
            consecuencia: "Ninguna",
            rutas: [enlace],
            categoria: .desarrollo,
            riesgo: .seguro,
            seleccionado: true
        )
        let res = Limpiador.limpiar([el], modo: .definitivo, progreso: { _, _ in }, capturar: {
            var p = Procesos()
            p.fiable = true
            return p
        })
        XCTAssertEqual(res.elementosLimpiados, 1)
        XCTAssertTrue(res.errores.isEmpty, "Errores inesperados: \(res.errores)")
        XCTAssertNotEqual(lstat(enlace.path, &st), 0, "El enlace roto debió haberse borrado")
    }

    // MARK: - SQLite: integra y vacuumSinRiesgo

    private func crearSQLite(_ nombre: String, sql: String) throws -> String {
        let ruta = tmpDir.appendingPathComponent(nombre).path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(ruta, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if let err {
            let msg = String(cString: err)
            sqlite3_free(err)
            XCTFail("Error creando SQLite \(nombre): \(msg)")
        }
        XCTAssertEqual(rc, SQLITE_OK)
        return ruta
    }

    func testRespaldoDeBaseIntegraRechazaArchivoVacio() throws {
        let vacia = tmpDir.appendingPathComponent("truncada.sqlite").path
        try Data().write(to: URL(fileURLWithPath: vacia))
        XCTAssertFalse(RespaldoDeBase.integra(vacia), "Una base truncada a 0 bytes nunca debe pasar integrity_check")

        let valida = try crearSQLite("valida.sqlite", sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t VALUES (1, 'hola');")
        XCTAssertTrue(RespaldoDeBase.integra(valida))
    }

    func testVacuumSinRiesgo() throws {
        let segura = try crearSQLite("segura.sqlite", sql: """
            CREATE TABLE a (id INTEGER PRIMARY KEY, x TEXT);
            CREATE TABLE b (id TEXT PRIMARY KEY, y TEXT);
            CREATE TABLE c (k1 TEXT, k2 INTEGER, PRIMARY KEY (k1, k2));
            CREATE TABLE d (id TEXT PRIMARY KEY, v BLOB) WITHOUT ROWID;
        """)
        XCTAssertTrue(Escaner.vacuumSinRiesgo(segura))

        // Tabla sin PRIMARY KEY pero con índice secundario: debe rechazarse.
        let sinPKConIndice = try crearSQLite("sin_pk.sqlite", sql: """
            CREATE TABLE eventos (msg TEXT, ts INTEGER);
            CREATE INDEX idx_ts ON eventos(ts);
        """)
        XCTAssertFalse(Escaner.vacuumSinRiesgo(sinPKConIndice))

        // Tabla virtual FTS5: debe rechazarse.
        let conFTS = try crearSQLite("con_fts.sqlite", sql: """
            CREATE TABLE docs (id INTEGER PRIMARY KEY, body TEXT);
            CREATE VIRTUAL TABLE docs_fts USING fts5(body);
        """)
        XCTAssertFalse(Escaner.vacuumSinRiesgo(conFTS))

        // Trigger que referencia rowid: debe rechazarse.
        let conTriggerRowid = try crearSQLite("con_trigger.sqlite", sql: """
            CREATE TABLE items (id TEXT PRIMARY KEY, body TEXT);
            CREATE TABLE audit (id INTEGER PRIMARY KEY, ref INTEGER);
            CREATE TRIGGER trg_items AFTER INSERT ON items BEGIN
                INSERT INTO audit(ref) VALUES (NEW.rowid);
            END;
        """)
        XCTAssertFalse(Escaner.vacuumSinRiesgo(conTriggerRowid))

        // PRIMARY KEY DESC: debe rechazarse.
        let conPKDesc = try crearSQLite("pk_desc.sqlite", sql: """
            CREATE TABLE desc_tbl (id INTEGER PRIMARY KEY DESC, v TEXT);
        """)
        XCTAssertFalse(Escaner.vacuumSinRiesgo(conPKDesc))
    }

    // MARK: - Nube (iCloud) mtime + contentAccessDate

    func testNubeNoSePuedeVerificaModificado() {
        let ahora = Date()
        let viejo = ahora.addingTimeInterval(-120 * 86400)
        let reciente = ahora.addingTimeInterval(-2 * 86400)
        let estado = Nube.Estado(
            enICloud: true, soloAqui: false, alDia: true, subido: true,
            subiendo: false, bajando: false, conflictos: false, abierto: viejo
        )
        XCTAssertNil(Nube.noSePuede(estado, ahora: ahora, minDias: 90, modificado: viejo))
        XCTAssertEqual(Nube.noSePuede(estado, ahora: ahora, minDias: 90, modificado: reciente), .reciente)
    }

    // MARK: - Xcode .xip y SemVer del SDK de Android

    func testVersionDeXipYCompararVersion() throws {
        let parsed = Escaner.versionDeXip("Xcode-16.2.0+16C5032a.xip")
        XCTAssertEqual(parsed?.version, "16.2")
        XCTAssertEqual(parsed?.compilacion, "16c5032a")
        XCTAssertEqual(parsed?.previa, false)

        let beta = Escaner.versionDeXip("Xcode_16.3_beta_2.xip")
        XCTAssertEqual(beta?.version, "16.3")
        XCTAssertNil(beta?.compilacion)
        XCTAssertEqual(beta?.previa, true)

        XCTAssertTrue(Escaner.compararVersion("35.0.0-rc4", "35.0.0"))
        XCTAssertFalse(Escaner.compararVersion("35.0.0", "35.0.0-rc4"))
        XCTAssertTrue(Escaner.compararVersion("34.0.0", "35.0.0-rc4"))

        // versionesDelSDK ignora subcarpetas alfabéticas (como "backup") y ordena SemVer
        let sdkTools = tmpDir.appendingPathComponent("build-tools")
        for sub in ["backup", "35.0.0", "35.0.0-rc4", "34.0.0"] {
            try FileManager.default.createDirectory(at: sdkTools.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let sdk = Escaner.versionesDelSDK(sdkTools)
        XCTAssertEqual(sdk.versiones.map(\.lastPathComponent), ["34.0.0", "35.0.0-rc4", "35.0.0"])
    }

    // MARK: - Shell.comando conserva el final de la salida > 1 MB

    func testShellComandoConservaCola() {
        let res = Shell.comando("/usr/bin/awk", ["BEGIN { s=\"\"; for(i=0;i<1000;i++) s=s \"AAAAAAAAAA\"; for(j=0;j<120;j++) printf \"%s\", s; print \"MARCADOR_FINAL\" }"], limite: 10)
        XCTAssertEqual(res.estado, 0)
        XCTAssertFalse(res.agotado)
        XCTAssertTrue(res.salida.hasSuffix("MARCADOR_FINAL\n"), "La cola de salida (>1 MB) debe conservarse")
        XCTAssertLessThanOrEqual(res.salida.utf8.count, 1_000_000, "Shell.comando debe acotar la salida al último 1 MB")
    }

    func testLimpiezaTerminalCombinada() {
        var informe = DatosDelSistema.Informe()
        XCTAssertNil(informe.limpiezaTerminal)
        // Por debajo de 500 MB no dispara registros todavía.
        informe.registros = DatosDelSistema.Registros(bytes: 400_000_000)
        XCTAssertNil(informe.limpiezaTerminal)
        // A partir de 500 MB sí entra en limpiezaTerminal.
        informe.registros = DatosDelSistema.Registros(bytes: 600_000_000)
        XCTAssertEqual(informe.limpiezaTerminal?.acciones, [.registros])
        XCTAssertEqual(informe.limpiezaTerminal?.bytes, 600_000_000)

        informe.registros = DatosDelSistema.Registros(bytes: 2_300_000_000)
        informe.restos = [
            DatosDelSistema.Resto(id: "clt", titulo: "CLT", detalle: "", bytes: 1_400_000_000,
                                  comando: "sudo rm -rf /Library/Developer/CommandLineTools", accion: .commandLineTools),
            DatosDelSistema.Resto(id: "ddi", titulo: "DDI", detalle: "", bytes: 270_000_000,
                                  comando: "sudo rm -rf /Library/Developer/DeveloperDiskImages", accion: .imagenesDDI),
            // CoreCapture sin accion no debe inflar bytes ni partes.
            DatosDelSistema.Resto(id: "/Library/Logs/CrashReporter/CoreCapture/Bluetooth", titulo: "BT", detalle: "", bytes: 90_000_000,
                                  comando: "sudo rm -rf /Library/Logs/CrashReporter/CoreCapture/Bluetooth/*", accion: nil),
            DatosDelSistema.Resto(id: "/System/Library/Caches/com.apple.coresymbolicationd", titulo: "Símbolos",
                                  detalle: "", bytes: nil, comando: "sudo rm -rf ...", accion: .simbolosSistema),
        ]
        let term = informe.limpiezaTerminal
        XCTAssertNotNil(term)
        XCTAssertEqual(term?.bytes, 3_970_000_000)
        XCTAssertEqual(term?.partes.count, 3)
        XCTAssertEqual(term?.acciones, [.registros, .commandLineTools, .imagenesDDI])
        XCTAssertEqual(informe.accionesRootExtras, [.simbolosSistema])
        for acc in DatosDelSistema.AccionSistema.allCases {
            XCTAssertFalse(acc.comandoFijo.isEmpty)
            XCTAssertFalse(acc.titulo.isEmpty)
        }
    }

    // MARK: - Compresor nativo LZFSE Tipo 12 (compresión + descompresión + banderas + seguridad)

    func testCompresorNativoLZFSEComprimeYDescomprime() throws {
        // Creamos una carpeta temporal aislada dentro de ~/Library/Caches (permitida por Seguridad.sePuedeModificar) y la borramos al terminar.
        let raiz = Rutas.enHome("Library/Caches/com.gustavo.limpiadormac.lzfse-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: raiz, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: raiz) }

        // Simulamos un archivo JSONL grande con texto repetitivo y bloques Base64 (como sesiones de Codex/Antigravity).
        let base64 = Data(repeating: 0x41, count: 1024).base64EncodedString()
        var contenido = Data()
        for i in 0..<400 {
            let linea = "{\"idx\":\(i),\"role\":\"assistant\",\"payload\":\"\(base64)\",\"ok\":true}\n"
            contenido.append(contentsOf: linea.utf8)
        }
        let archivo = raiz.appendingPathComponent("sesion.jsonl")
        try contenido.write(to: archivo)

        // También un archivo con bandera UF_HIDDEN para verificar que las banderas extra se preservan intactas.
        let oculto = raiz.appendingPathComponent(".oculto.log")
        try contenido.write(to: oculto)
        XCTAssertEqual(chflags(oculto.path, UInt32(UF_HIDDEN)), 0)

        // Envejecemos ambos archivos 3 días para cumplir minDias: 1.
        let hace3Dias = time_t(Date().timeIntervalSince1970 - 3 * 86400)
        var ts = [timespec(tv_sec: hace3Dias, tv_nsec: 0), timespec(tv_sec: hace3Dias, tv_nsec: 0)]
        XCTAssertEqual(utimensat(AT_FDCWD, archivo.path, &ts, AT_SYMLINK_NOFOLLOW), 0)
        XCTAssertEqual(utimensat(AT_FDCWD, oculto.path, &ts, AT_SYMLINK_NOFOLLOW), 0)

        let antes = try XCTUnwrap(Compresor.EstadoArchivo(ruta: archivo.path))
        XCTAssertEqual(antes.banderas & UInt32(UF_COMPRESSED), 0)

        let comp = Compresion(raices: [raiz.path], minDias: 1, apps: false, ignorarCtime: true)
        let resComp = Compresor.comprimir(comp)
        XCTAssertTrue(resComp.fallos.isEmpty, "Fallos al comprimir: \(resComp.fallos)")
        XCTAssertEqual(resComp.comprimidos, 2)
        XCTAssertGreaterThan(resComp.ahorro, 500_000, "LZFSE Tipo 12 debe ahorrar >500 KB en JSONL/Base64")

        let despues = try XCTUnwrap(Compresor.EstadoArchivo(ruta: archivo.path))
        XCTAssertNotEqual(despues.banderas & UInt32(UF_COMPRESSED), 0, "Debe quedar marcado UF_COMPRESSED")
        XCTAssertLessThan(despues.ocupa, antes.ocupa / 4, "El tamaño real en bloques APFS debe reducirse drásticamente")
        XCTAssertEqual(despues.tamano, antes.tamano)
        XCTAssertEqual(despues.modificado, antes.modificado)
        XCTAssertEqual(try Data(contentsOf: archivo), contenido, "La lectura transparente del kernel debe devolver los mismos bytes")

        let ocultoDespues = try XCTUnwrap(Compresor.EstadoArchivo(ruta: oculto.path))
        XCTAssertNotEqual(ocultoDespues.banderas & UInt32(UF_COMPRESSED), 0)
        XCTAssertNotEqual(ocultoDespues.banderas & UInt32(UF_HIDDEN), 0, "UF_HIDDEN debe preservarse al comprimir")
        XCTAssertEqual(try Data(contentsOf: oculto), contenido)

        // Descompresión nativa en streaming de vuelta a archivo normal.
        let resDes = Compresor.descomprimir([archivo.path, oculto.path], raiz: raiz.path, apps: false)
        XCTAssertTrue(resDes.fallos.isEmpty, "Fallos al descomprimir: \(resDes.fallos)")
        XCTAssertEqual(resDes.comprimidos, 2)

        let restaurado = try XCTUnwrap(Compresor.EstadoArchivo(ruta: archivo.path))
        XCTAssertEqual(restaurado.banderas & UInt32(UF_COMPRESSED), 0)
        XCTAssertEqual(try Data(contentsOf: archivo), contenido)

        let ocultoRestaurado = try XCTUnwrap(Compresor.EstadoArchivo(ruta: oculto.path))
        XCTAssertEqual(ocultoRestaurado.banderas & UInt32(UF_COMPRESSED), 0)
        XCTAssertNotEqual(ocultoRestaurado.banderas & UInt32(UF_HIDDEN), 0, "UF_HIDDEN debe preservarse al descomprimir")
    }

    func testCompresorSeguridadDevolverEscrituraYRecogerRestos() throws {
        // 1. devolverEscritura nunca debe conceder g+w ni o+w.
        let f = tmpDir.appendingPathComponent("permisos.txt")
        try Data("hola".utf8).write(to: f)
        chmod(f.path, 0o444)
        Compresor.devolverEscritura(f.path, modo: 0o666)
        var st = stat()
        XCTAssertEqual(lstat(f.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o022, 0, "devolverEscritura nunca debe conceder g+w ni o+w")
        XCTAssertTrue((st.st_mode & 0o7777) == 0o444 || (st.st_mode & 0o7777) == 0o644)

        // Con modo seguro solo para propietario (0o644) sí debe restaurar escritura del propietario.
        chmod(f.path, 0o444)
        Compresor.devolverEscritura(f.path, modo: 0o644)
        XCTAssertEqual(lstat(f.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o7777, 0o644)

        // 2. recogerRestos debe ignorar carpetas temporales con permisos distintos de 0o700 y rutas fuera de la raíz.
        let raiz = tmpDir.appendingPathComponent("raiz-segura")
        let fuera = tmpDir.appendingPathComponent("fuera.txt")
        try FileManager.default.createDirectory(at: raiz, withIntermediateDirectories: true)
        try Data("secreto".utf8).write(to: fuera)
        chmod(fuera.path, 0o444)

        let tempInsegura = raiz.appendingPathComponent(".limpiador-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempInsegura, withIntermediateDirectories: true)
        chmod(tempInsegura.path, 0o755)
        let manifiesto = Compresor.lineaDeManifiesto("0/fuera.txt", 0o644, fuera.path)
        try Data(manifiesto.utf8).write(to: tempInsegura.appendingPathComponent("lote.txt"))

        _ = Compresor.recogerRestos(en: raiz.path)
        XCTAssertEqual(lstat(fuera.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o7777, 0o444, "recogerRestos nunca debe modificar archivos fuera de su raíz ni confiar en 0o755")
    }

    // MARK: - Escudos preventivos, Tamanos.hijos y bloqueos de Gradle / Compresión

    func testEscudoGradlePreventivo() throws {
        XCTAssertFalse(EscudosPreventivos.escudoGradleActivo(en: tmpDir))
        XCTAssertTrue(EscudosPreventivos.activarEscudoGradle(true, en: tmpDir))
        XCTAssertTrue(EscudosPreventivos.escudoGradleActivo(en: tmpDir))
        let script = try String(contentsOf: EscudosPreventivos.rutaScriptGradle(en: tmpDir), encoding: .utf8)
        XCTAssertTrue(script.contains("beforeSettings"))
        XCTAssertTrue(script.contains("settings.caches"))
        XCTAssertTrue(EscudosPreventivos.activarEscudoGradle(false, en: tmpDir))
        XCTAssertFalse(EscudosPreventivos.escudoGradleActivo(en: tmpDir))
    }

    func testTamanosHijosSinDu() throws {
        let sub = tmpDir.appendingPathComponent("subcarpeta")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 0x22, count: 120_000).write(to: sub.appendingPathComponent("grande.bin"))
        try Data(repeating: 0x11, count: 20_000).write(to: tmpDir.appendingPathComponent("pequeno.bin"))

        let hijos = Tamanos.hijos(de: tmpDir)
        XCTAssertEqual(hijos.count, 2)
        XCTAssertEqual(hijos.first?.url.lastPathComponent, "subcarpeta")
        XCTAssertGreaterThan(hijos.first?.tamano ?? 0, hijos.last?.tamano ?? 0)
    }

    func testCierreDeAppsIncluyeCompresionYBloqueoGradle() {
        var p = Procesos()
        p.fiable = true
        p.apps = [Procesos.AppAbierta(nombre: "ChatGPT", bundleID: "com.openai.codex", normal: true, pid: 99991, url: nil)]
        p.gradle = true
        p.versionesGradle = ["8.11.1"]
        p.pidsGradleDaemon = [99992]

        var elComp = Elemento(
            nombre: "Comprimir entornos de Codex",
            detalle: "Compresión LZFSE",
            consecuencia: "Ninguna",
            rutas: [tmpDir],
            tamano: 700_000_000,
            categoria: .comprimir,
            riesgo: .seguro
        )
        elComp.accion = .comprimir(Compresion(raices: [tmpDir.path], minDias: 1, apps: false, ignorarCtime: true))
        elComp.marcable = true
        elComp.nivel = .maximo
        elComp.enUso = .app(nombre: "ChatGPT", claves: ["com.openai.codex"])

        let bloqueosApps = CierreDeApps.bloqueos([elComp], p)
        XCTAssertEqual(bloqueosApps.count, 1, "Los elementos .comprimir bloqueados por una app deben ofrecerse en Cerrar y limpiar")
        XCTAssertEqual(bloqueosApps.first?.bundleID, "com.openai.codex")

        var elGradle = Elemento(
            nombre: "Transformaciones de Gradle 8.11.1",
            detalle: "Caché",
            consecuencia: "Se regenera",
            rutas: [tmpDir],
            tamanosRutas: [900_000_000],
            tamano: 900_000_000,
            categoria: .desarrollo,
            riesgo: .seguro
        )
        elGradle.marcable = true
        elGradle.nivel = .maximo
        elGradle.dueno = "Gradle"
        elGradle.enUso = .gradleVersion("8.11.1")

        let bg = CierreDeGradle.bloqueo([elGradle], p)
        XCTAssertNotNil(bg, "Los elementos bloqueados por GradleDaemon ocioso deben ofrecerse en TarjetaGradleBloqueo")
        XCTAssertEqual(bg?.bytes, 900_000_000)
        XCTAssertEqual(bg?.compilando, false)

        p.gradleCompilando = true
        XCTAssertEqual(CierreDeGradle.bloqueo([elGradle], p)?.compilando, true)
    }

    func testClonadorEnCarpetaSoloLectura0500() throws {
        // Carpeta temporal dentro de ~/Library/Caches (permitida por Seguridad.sePuedeModificar para Clonador.unir).
        let base = Rutas.enHome("Library/Caches/com.gustavo.limpiadormac.clon-test-\(UUID().uuidString)")
        let dirOrig = base.appendingPathComponent("orig")
        let dirSoloLectura = base.appendingPathComponent("gen-0500")
        try FileManager.default.createDirectory(at: dirOrig, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirSoloLectura, withIntermediateDirectories: true)
        defer {
            _ = chmod(dirSoloLectura.path, 0o700)
            try? FileManager.default.removeItem(at: base)
        }

        let datos = Data((0..<2_000_000).map { UInt8($0 & 0xFF) })
        let orig = dirOrig.appendingPathComponent("node")
        let copia = dirSoloLectura.appendingPathComponent("node")
        try datos.write(to: orig)
        try datos.write(to: copia)
        XCTAssertEqual(chmod(copia.path, 0o500), 0)
        XCTAssertEqual(chmod(dirSoloLectura.path, 0o500), 0)

        let stOrig = try XCTUnwrap(Compresor.EstadoArchivo(ruta: orig.path))
        let stCopia = try XCTUnwrap(Compresor.EstadoArchivo(ruta: copia.path))
        let union = Clonacion(
            original: .init(ruta: orig.path, tamano: stOrig.tamano, modificado: stOrig.modificado),
            copias: [.init(ruta: copia.path, tamano: stCopia.tamano, modificado: stCopia.modificado)]
        )
        let res = Clonador.unir(union)
        XCTAssertTrue(res.fallos.isEmpty, "Fallos al clonar en carpeta 0500: \(res.fallos)")
        XCTAssertEqual(res.unidas.count, 1)
        XCTAssertGreaterThan(res.ahorro, 1_500_000)

        // Verificar que la carpeta volvió a 0500 y que el contenido sigue intacto.
        var stDir = stat()
        XCTAssertEqual(lstat(dirSoloLectura.path, &stDir), 0)
        XCTAssertEqual(stDir.st_mode & 0o7777, 0o500, "Clonador debe restaurar los permisos 0500 originales")
        XCTAssertEqual(try Data(contentsOf: copia), datos)
    }

    func testCompresorLoteConcurrenteSinCrash() throws {
        // Prueba de estrés real con 16 archivos simultáneos en un lote (ejercita todos los hilos de concurrentPerform).
        let raiz = Rutas.enHome("Library/Caches/com.gustavo.limpiadormac.lote-stress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: raiz, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: raiz) }

        let hace2Dias = time_t(Date().timeIntervalSince1970 - 2 * 86400)
        var ts = [timespec(tv_sec: hace2Dias, tv_nsec: 0), timespec(tv_sec: hace2Dias, tv_nsec: 0)]
        let bloque = Data(String(repeating: "{\"evento\":\"prueba_lote_lzfse\",\"ok\":true}\n", count: 3500).utf8)
        var rutas: [String] = []
        for i in 0..<16 {
            let u = raiz.appendingPathComponent("archivo_\(i).jsonl")
            try bloque.write(to: u)
            XCTAssertEqual(utimensat(AT_FDCWD, u.path, &ts, AT_SYMLINK_NOFOLLOW), 0)
            rutas.append(u.path)
        }

        let resComp = Compresor.comprimir(Compresion(raices: [raiz.path], minDias: 1, apps: false, ignorarCtime: true))
        XCTAssertTrue(resComp.fallos.isEmpty, "Fallos en lote concurrente: \(resComp.fallos)")
        XCTAssertEqual(resComp.comprimidos, 16)
        XCTAssertGreaterThan(resComp.ahorro, 1_000_000)

        let resDes = Compresor.descomprimir(rutas, raiz: raiz.path, apps: false)
        XCTAssertTrue(resDes.fallos.isEmpty, "Fallos descomprimiendo lote concurrente: \(resDes.fallos)")
        XCTAssertEqual(resDes.comprimidos, 16)
        for p in rutas {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: p)), bloque)
        }
    }

    @MainActor
    func testRenderizadoHojaMaximoYResultadoSinCiclo() throws {
        // Inicializar AppKit offscreen para ejecutar ciclos reales de layout SwiftUI (AttributeGraph).
        _ = NSApplication.shared
        let almacen = Almacen()
        var el1 = Elemento(nombre: "Caché prueba", detalle: "d", consecuencia: "c", rutas: [tmpDir],
                           tamanosRutas: [200_000_000], tamano: 200_000_000, categoria: .cachesApps, riesgo: .seguro, seleccionado: true)
        el1.marcable = true
        el1.nivel = .normal
        almacen.elementos = [el1]
        almacen.analizado = true

        // Esta prueba de maquetación no debe iniciar mediciones ni pedir autenticación.
        EstadoSistema.compartido.inyectarInformeParaPruebas(.init())
        defer { EstadoSistema.compartido.inyectarInformeParaPruebas(nil) }

        // 1. VistaPrincipal + cambio de secciones (Resumen, Datos del sistema, Categoría).
        let ventana = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1200, height: 740),
                               styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let hostP = NSHostingView(rootView: VistaPrincipal().environmentObject(almacen).frame(minWidth: 1180, minHeight: 700))
        ventana.contentView = hostP
        hostP.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        almacen.seccion = .sistema
        hostP.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        almacen.seccion = .categoria(.cachesApps)
        almacen.detalle = el1.id
        hostP.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // 2. HojaConfirmacion.
        let hostC = NSHostingView(rootView: HojaConfirmacion().environmentObject(almacen))
        let ventC = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 600, height: 600),
                             styleMask: [.titled], backing: .buffered, defer: false)
        ventC.contentView = hostC
        hostC.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // 3. HojaMaximo: montaje inicial, ejecución de `.task` (escudos), llegada de `informe` con TODAS las tarjetas
        //    (incluyendo bloqueo de Gradle) y transición a `ProgresoLimpieza`.
        let ventM = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 720, height: 760),
                             styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: HojaMaximo().environmentObject(almacen))
        host.frame = NSRect(x: 0, y: 0, width: 680, height: 700)
        ventM.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        host.layoutSubtreeIfNeeded()

        var inf = DatosDelSistema.Informe()
        inf.registros = DatosDelSistema.Registros(bytes: 1_100_000_000)
        inf.restos = [
            DatosDelSistema.Resto(id: "/Library/LaunchDaemons/com.ejemplo.huerfano.plist", titulo: "Huérfano", detalle: "d", bytes: 15_000_000, comando: "sudo rm x"),
        ]
        inf.optAppsRoot = OptimizadorAppsRoot.Resumen(
            apps: [OptimizadorAppsRoot.AppRoot(ruta: "/Applications/Word.app", nombre: "Word", bundleID: "com.ms.word", equipo: "UBF8T346G9", abierta: false)],
            ahorroClonacion: 1_370_000_000, archivosClonables: 1196, ahorroCompresion: 1_090_000_000, archivosComprimibles: 500
        )
        inf.recursos = [
            DatosDelSistema.Recurso(id: .prediccionXcode, titulo: "Modelo predictivo", icono: "hammer", bytes: 2_480_000_000, liberable: 2_480_000_000, que: "q", medida: "m"),
            DatosDelSistema.Recurso(id: .dictado, titulo: "Dictado", icono: "mic", bytes: 1_290_000_000, quiza: 1_290_000_000, que: "q", medida: "m"),
        ]
        EstadoSistema.compartido.inyectarInformeParaPruebas(inf)
        almacen.inyectarBloqueoGradleParaPruebas(
            BloqueoDeGradle(versiones: ["8.14"], pids: [99999], compilando: false, elementos: [el1.id], bytes: el1.tamano)
        )
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        almacen.limpiando = true
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        almacen.limpiando = false
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // 4. HojaResultado con todas las secciones visibles.
        var res = ResultadoLimpieza(elementosLimpiados: 4, bytesLimpiados: 1_900_000_000, libreAntes: 140_000_000_000,
                                    libreDespues: 141_900_000_000, errores: ["Error ejemplo"], modo: .definitivo,
                                    omitidos: ["Omitido ejemplo"], forzadosAPapelera: 0, restaurables: 0)
        res.maximo = true
        res.comprimido = 1_890_000_000
        res.volveraACrecer = ["cachés"]
        let hostRes = NSHostingView(rootView: HojaResultado(resultado: res).environmentObject(almacen))
        hostRes.frame = NSRect(x: 0, y: 0, width: 520, height: 600)
        ventM.contentView = hostRes
        hostRes.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        EstadoSistema.compartido.inyectarInformeParaPruebas(nil)
    }

    // MARK: - Regresión 190 GB: Compresor, Rutas.real, CoreSpotlight, Rust y AccionSistema

    func testCompresorSaltaSQLiteSinExtensionYPermiteAppsInternas() throws {
        // Carpeta temporal aislada en ~/Library/Caches (permitida por Seguridad.sePuedeModificar) y borrada en defer.
        let raiz = Rutas.enHome("Library/Caches/com.gustavo.limpiadormac.sqlite-apps-test-\(UUID().uuidString)")
        let appInternaRes = raiz.appendingPathComponent("Interna.app/Contents/Resources")
        try FileManager.default.createDirectory(at: appInternaRes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: raiz) }

        // 1. Archivo sin extensión con cabecera mágica de SQLite3 + 128 KB muy compresibles: debe excluirse siempre.
        let sqliteSinExt = raiz.appendingPathComponent("base_sin_extension")
        var datosSQLite = Data("SQLite format 3\0".utf8)
        datosSQLite.append(Data(repeating: 0x41, count: 128 * 1024))
        try datosSQLite.write(to: sqliteSinExt)

        // 2. Archivo repetitivo de 128 KB dentro de Interna.app: solo entra con permitirAppsInternas == true.
        let archivoEnApp = appInternaRes.appendingPathComponent("recurso.txt")
        try Data(repeating: 0x42, count: 128 * 1024).write(to: archivoEnApp)

        // 3. Archivo normal de control fuera de .app para confirmar que la búsqueda funciona en la raíz.
        let archivoNormal = raiz.appendingPathComponent("normal.txt")
        try Data(repeating: 0x43, count: 128 * 1024).write(to: archivoNormal)

        let hace3Dias = time_t(Date().timeIntervalSince1970 - 3 * 86400)
        var ts = [timespec(tv_sec: hace3Dias, tv_nsec: 0), timespec(tv_sec: hace3Dias, tv_nsec: 0)]
        for url in [sqliteSinExt, archivoEnApp, archivoNormal] {
            XCTAssertEqual(utimensat(AT_FDCWD, url.path, &ts, AT_SYMLINK_NOFOLLOW), 0)
        }

        let sinInternas = Compresion(raices: [raiz.path], minDias: 1, apps: false, ignorarCtime: true, permitirAppsInternas: false)
        let busqSin = Compresor.buscar(sinInternas, abiertos: ArchivosAbiertos(), ignorarAbiertos: true)
        let rutasSin = Set(busqSin.candidatos.map(\.ruta))
        XCTAssertFalse(rutasSin.contains(sqliteSinExt.path), "Un archivo SQLite sin extensión nunca debe comprimirse")
        XCTAssertFalse(rutasSin.contains(archivoEnApp.path), "Con permitirAppsInternas=false se debe saltar Interna.app")
        XCTAssertTrue(rutasSin.contains(archivoNormal.path), "El archivo normal compresible debe detectarse")

        let conInternas = Compresion(raices: [raiz.path], minDias: 1, apps: false, ignorarCtime: true, permitirAppsInternas: true)
        let busqCon = Compresor.buscar(conInternas, abiertos: ArchivosAbiertos(), ignorarAbiertos: true)
        let rutasCon = Set(busqCon.candidatos.map(\.ruta))
        XCTAssertFalse(rutasCon.contains(sqliteSinExt.path), "Un archivo SQLite sin extensión debe seguir excluido con permitirAppsInternas=true")
        XCTAssertTrue(rutasCon.contains(archivoEnApp.path), "Con permitirAppsInternas=true sí debe detectarse el archivo dentro de Interna.app")
        XCTAssertTrue(rutasCon.contains(archivoNormal.path))
    }

    func testCompresorDevolverEscrituraPermisosGrupo() throws {
        // Archivo con modo original 0o664 (p. ej. grupo staff/admin) dejado en 0o444 durante el swap atómico:
        // devolverEscritura debe recuperar u+w (0o644) sin conceder g+w/o+w y sin dejarlo atascado en 0o444.
        let f = tmpDir.appendingPathComponent("permisos-grupo-664.txt")
        try Data("contenido de prueba".utf8).write(to: f)
        XCTAssertEqual(chmod(f.path, 0o664), 0)
        XCTAssertEqual(chmod(f.path, 0o444), 0)

        Compresor.devolverEscritura(f.path, modo: 0o664)
        var st = stat()
        XCTAssertEqual(lstat(f.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o7777, 0o644,
                       "devolverEscritura debe restaurar u+w (0o644) cuando el modo original era 0o664, sin dejarlo en 0o444")
    }

    func testRutasRealNoColapsaSymlinkPadre() throws {
        let destino = tmpDir.appendingPathComponent("destino")
        let sub = destino.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)

        let objetivoReal = destino.appendingPathComponent("objetivo")
        try Data("real".utf8).write(to: objetivoReal)

        // Señuelo en el padre léxico: si se colapsara sym/.. antes de resolver el symlink, devolvería este por error.
        let objetivoLexico = tmpDir.appendingPathComponent("objetivo")
        try Data("lexico".utf8).write(to: objetivoLexico)

        let sym = tmpDir.appendingPathComponent("sym")
        try FileManager.default.createSymbolicLink(atPath: sym.path, withDestinationPath: sub.path)

        let rutaConPadre = URL(fileURLWithPath: sym.path + "/../objetivo")
        let resuelta = Rutas.real(rutaConPadre)
        XCTAssertEqual(resuelta, Rutas.real(objetivoReal), "Rutas.real debe seguir sym antes de resolver '..'")
        XCTAssertNotEqual(resuelta, Rutas.real(objetivoLexico), "Rutas.real nunca debe colapsar léxicamente sym/..")
    }

    func testCoreSpotlightDiagnosticoSintetico() throws {
        let homeTemp = tmpDir.appendingPathComponent("home-spotlight")
        let csDir = homeTemp.appendingPathComponent("Library/Metadata/CoreSpotlight")
        let reportsDir = csDir.appendingPathComponent("IndexDropReports")
        let keyphraseDir = csDir.appendingPathComponent("DocumentProcessing/PipelineStorage/Keyphrase")
        try FileManager.default.createDirectory(at: reportsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: keyphraseDir, withIntermediateDirectories: true)

        // Heartbeat con 5_000_000 docids y 10_000 object_sdb (ratio exacto = 500x).
        let heartbeat: [String: Any] = [
            "index_c_num_docids": 5_000_000,
            "index_c_num_object_sdb": 10_000,
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: heartbeat, format: .xml, options: 0)
        try plistData.write(to: reportsDir.appendingPathComponent("spotlight_heartbeat_last.plist"))

        // Pipeline atascado: bookmarks.json con más de 48 h sin actualizarse (72 h) y un journal reciente pendiente.
        let bookmarks = keyphraseDir.appendingPathComponent("bookmarks.json")
        try Data("{}".utf8).write(to: bookmarks)
        let hace72Horas = time_t(Date().timeIntervalSince1970 - 72 * 3600)
        var ts = [timespec(tv_sec: hace72Horas, tv_nsec: 0), timespec(tv_sec: hace72Horas, tv_nsec: 0)]
        XCTAssertEqual(utimensat(AT_FDCWD, bookmarks.path, &ts, AT_SYMLINK_NOFOLLOW), 0)
        try Data(repeating: 0xAA, count: 8_192).write(to: keyphraseDir.appendingPathComponent("evt_v12_journalAttr_5276.journal"))

        // Archivo de prueba dentro de CoreSpotlight para garantizar tamaño > 0 en disco.
        try Data(repeating: 0x55, count: 65_536).write(to: csDir.appendingPathComponent("store.db"))

        let estado = try XCTUnwrap(CoreSpotlightDiagnostico.analizar(en: homeTemp, umbralMinimo: 0))
        XCTAssertTrue(estado.inflado, "Con 5M docids y 10K objetos el índice debe marcarse como inflado")
        XCTAssertEqual(estado.ratioInflado, 500)
        XCTAssertTrue(estado.pipelinesAtascados.contains("Keyphrase"),
                      "Debe detectar Keyphrase en pipelinesAtascados; actuales: \(estado.pipelinesAtascados)")
    }

    func testHashesObsoletosRustYAccionesSistema190GB() throws {
        let targetDir = tmpDir.appendingPathComponent("proyecto-rust/target")
        let buildDir = targetDir.appendingPathComponent("debug/build")
        try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)

        let ahora = Date().timeIntervalSince1970
        let specs: [(nombre: String, diasAtras: Double)] = [
            ("micrate-aaaaaaaaaaaaaaaa", 10),
            ("micrate-bbbbbbbbbbbbbbbb", 5),
            ("micrate-cccccccccccccccc", 1),
            ("unico-1111111111111111", 20),
        ]
        for spec in specs {
            let dir = buildDir.appendingPathComponent(spec.nombre)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let archivo = dir.appendingPathComponent("build-script-build")
            try Data(repeating: 0x33, count: 32_768).write(to: archivo)

            let sec = time_t(ahora - spec.diasAtras * 86400)
            var ts = [timespec(tv_sec: sec, tv_nsec: 0), timespec(tv_sec: sec, tv_nsec: 0)]
            XCTAssertEqual(utimensat(AT_FDCWD, archivo.path, &ts, AT_SYMLINK_NOFOLLOW), 0)
            XCTAssertEqual(utimensat(AT_FDCWD, dir.path, &ts, AT_SYMLINK_NOFOLLOW), 0)
        }

        let res = Escaner.hashesObsoletosRust(en: targetDir.path)
        let nombres = Set(res.rutas.map(\.lastPathComponent))
        XCTAssertEqual(nombres, ["micrate-aaaaaaaaaaaaaaaa", "micrate-bbbbbbbbbbbbbbbb"],
                       "Debe devolver exactamente los 2 hashes antiguos y conservar el más reciente y el crate único")
        XCTAssertEqual(res.cratesAfectados, 1)
        XCTAssertGreaterThan(res.bytesPrivados, 0)

        let cmdSDK = DatosDelSistema.AccionSistema.sdkAnteriorCLT.comandoFijo
        XCTAssertFalse(cmdSDK.isEmpty)
        XCTAssertTrue(cmdSDK.contains("MacOSX.sdk"),
                      "sdkAnteriorCLT.comandoFijo debe incluir guarda de seguridad MacOSX.sdk")

        let cmdXcode = DatosDelSistema.AccionSistema.restosXcodeSistema.comandoFijo
        XCTAssertFalse(cmdXcode.isEmpty)
        XCTAssertTrue(cmdXcode.contains("! -d /Applications/Xcode.app"),
                      "restosXcodeSistema.comandoFijo debe incluir guarda de seguridad '! -d /Applications/Xcode.app'")
    }

    // MARK: - Regresión v3.8.0: terceros .pem, Compresor 4 KiB/Tipo 12, Clonador rollback, AccionSistema, PlanMaximo y ResultadoMaximoRoot

    func testCachesDePaquetesTercerosNoBloqueaBunPem() throws {
        // 1. Validar que Seguridad sigue protegiendo llaves SSH reales del usuario.
        let homeReal = Rutas.home.path
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: homeReal + "/.ssh/id_rsa")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: homeReal + "/.ssh")))

        // 2. Construir una casa sintética aislada con .bun/install/cache/expo-updates/test.pem.
        let casa = tmpDir.appendingPathComponent("casa-bun")
        let bunPkg = casa.appendingPathComponent(".bun/install/cache/expo-updates")
        let casaTmp = tmpDir.appendingPathComponent("tmp-aislado")
        let casaTemp = tmpDir.appendingPathComponent("var-aislado")
        let casaBrew = tmpDir.appendingPathComponent("brew-aislado")
        for dir in [bunPkg, casaTmp, casaTemp.appendingPathComponent("T"), casaTemp.appendingPathComponent("C"), casaBrew] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let bunPem = bunPkg.appendingPathComponent("test.pem")
        let bunBlob = bunPkg.appendingPathComponent("paquete.bin")
        try Data("-----BEGIN CERTIFICATE-----\nTEST_FIXTURE\n-----END CERTIFICATE-----\n".utf8).write(to: bunPem)
        try Data(repeating: 0x42, count: 2_000_000).write(to: bunBlob)
        let bunCache = casa.appendingPathComponent(".bun/install/cache")
        let bunInstall = casa.appendingPathComponent(".bun/install")
        let bunRoot = casa.appendingPathComponent(".bun")
        let hace2Dias = time_t(Date().timeIntervalSince1970 - 2 * 86400)
        var ts = [timespec(tv_sec: hace2Dias, tv_nsec: 0), timespec(tv_sec: hace2Dias, tv_nsec: 0)]
        for u in [bunPem, bunBlob, bunPkg, bunCache, bunInstall, bunRoot] {
            XCTAssertEqual(utimensat(AT_FDCWD, u.path, &ts, AT_SYMLINK_NOFOLLOW), 0)
        }

        // Localizar el binario compilado de LimpiadorMac en el mismo directorio de productos que el bundle/runner de tests.
        let dirBundle = Bundle(for: LimpiadorMacTests.self).bundleURL.deletingLastPathComponent()
        let dirArgv0 = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).deletingLastPathComponent()
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let candidatosBin = [
            dirBundle.appendingPathComponent("LimpiadorMac"),
            dirBundle.deletingLastPathComponent().appendingPathComponent("LimpiadorMac"),
            dirArgv0.appendingPathComponent("LimpiadorMac"),
            cwd.appendingPathComponent(".build/debug/LimpiadorMac"),
            cwd.appendingPathComponent(".build/arm64-apple-macosx/debug/LimpiadorMac"),
        ]
        let binario = try XCTUnwrap(
            candidatosBin.first { FileManager.default.isExecutableFile(atPath: $0.path) },
            "No se encontró el binario LimpiadorMac junto a \(dirBundle.path)"
        )

        let entorno: [String: String] = [
            "LIMPIADOR_CASA": casa.path,
            "LIMPIADOR_TMP": casaTmp.path,
            "LIMPIADOR_TEMPORALES": casaTemp.path,
            "LIMPIADOR_HOMEBREW": casaBrew.path,
            "LIMPIADOR_SIN_CTIME": "1",
        ]
        func parsearSensibles(_ salida: String) -> Int? {
            guard let linea = salida.split(separator: "\n").first(where: { $0.hasPrefix("Sensibles: ") }) else { return nil }
            let resto = linea.dropFirst("Sensibles: ".count)
            return resto.split(separator: " ").first.flatMap { Int($0) }
        }

        // Pasada 1: solo .bun/install/cache/expo-updates/test.pem -> NO debe bloquear Caché de Bun como Cuidado/Claves.
        let r1 = Shell.comando(binario.path, ["--diagnostico", "--motivos"], entorno: entorno, limite: 30)
        XCTAssertEqual(r1.estado, 0, "Fallo en --diagnostico pasada 1: \(r1.salida)")
        let sensiblesSoloBun = try XCTUnwrap(parsearSensibles(r1.salida), "Falta línea Sensibles en salida:\n\(r1.salida)")
        let lineaBun = r1.salida.split(separator: "\n").first { $0.contains("Caché de Bun") }
        XCTAssertNotNil(lineaBun, "Debe detectarse Caché de Bun en la casa sintética")
        XCTAssertTrue(lineaBun?.contains("Seguro") == true,
                      "Caché de Bun con test.pem de terceros debe seguir siendo Seguro; línea: \(lineaBun ?? "")")
        XCTAssertFalse(lineaBun?.contains("Cuidado") == true,
                       "Caché de Bun no debe subir a Cuidado por test.pem en .bun/install/cache")

        // Pasada 2: añadir ~/.ssh/id_rsa y ~/Downloads/secret.pem -> SÍ deben detectarse (+2 sensibles).
        let sshDir = casa.appendingPathComponent(".ssh")
        let downloadsDir = casa.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        try Data("-----BEGIN OPENSSH PRIVATE KEY-----\nTEST\n-----END OPENSSH PRIVATE KEY-----\n".utf8)
            .write(to: sshDir.appendingPathComponent("id_rsa"))
        try Data("-----BEGIN PRIVATE KEY-----\nTEST\n-----END PRIVATE KEY-----\n".utf8)
            .write(to: downloadsDir.appendingPathComponent("secret.pem"))

        let r2 = Shell.comando(binario.path, ["--diagnostico", "--motivos"], entorno: entorno, limite: 30)
        XCTAssertEqual(r2.estado, 0, "Fallo en --diagnostico pasada 2: \(r2.salida)")
        let sensiblesConClaves = try XCTUnwrap(parsearSensibles(r2.salida), "Falta línea Sensibles en pasada 2")
        XCTAssertEqual(sensiblesConClaves, sensiblesSoloBun + 2,
                       "~/.ssh/id_rsa y ~/Downloads/secret.pem deben seguir marcándose como sensibles (+2)")
    }

    func testCompresorTipoDecmpfsYTamanoMinimo() throws {
        XCTAssertEqual(Compresor.tamanoMinimo, 4_097)

        let raiz = Rutas.enHome("Library/Caches/com.gustavo.limpiadormac.mini8k-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: raiz, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: raiz) }

        // Archivo compresible de exactamente 8 KiB (2 bloques APFS de 4 KiB).
        let patron = Data("LimpiadorMac_LZFSE_Tipo12_8KiB_Repeticion_APFS_\n".utf8)
        var contenido = Data()
        while contenido.count < 8_192 {
            contenido.append(patron)
        }
        contenido = contenido.prefix(8_192)
        XCTAssertEqual(contenido.count, 8_192)

        let archivo = raiz.appendingPathComponent("pequeno8k.txt")
        try contenido.write(to: archivo)
        let hace3Dias = time_t(Date().timeIntervalSince1970 - 3 * 86400)
        var ts = [timespec(tv_sec: hace3Dias, tv_nsec: 0), timespec(tv_sec: hace3Dias, tv_nsec: 0)]
        XCTAssertEqual(utimensat(AT_FDCWD, archivo.path, &ts, AT_SYMLINK_NOFOLLOW), 0)

        let antes = try XCTUnwrap(Compresor.EstadoArchivo(ruta: archivo.path))
        XCTAssertGreaterThanOrEqual(antes.ocupa, 8_192)
        XCTAssertNil(Compresor.tipoDecmpfs(archivo.path))

        let comp = Compresion(raices: [raiz.path], minDias: 1, apps: false, ignorarCtime: true)
        let res = Compresor.comprimir(comp)
        XCTAssertTrue(res.fallos.isEmpty, "Fallos comprimiendo archivo de 8 KiB: \(res.fallos)")
        XCTAssertEqual(res.comprimidos, 1)
        XCTAssertGreaterThanOrEqual(res.ahorro, 4_096, "Un archivo compresible de 8 KiB debe ahorrar al menos 1 bloque APFS (4 KiB)")

        XCTAssertEqual(Compresor.tipoDecmpfs(archivo.path), 12, "Debe quedar comprimido con APFS DECMPFS Tipo 12 (LZFSE)")
        let despues = try XCTUnwrap(Compresor.EstadoArchivo(ruta: archivo.path))
        XCTAssertLessThan(despues.ocupa, antes.ocupa)
        XCTAssertEqual(try Data(contentsOf: archivo), contenido)
    }

    func testClonadorRollbackAntesDeConfirmar() throws {
        let base = Rutas.enHome("Library/Caches/com.gustavo.limpiadormac.rollback-test-\(UUID().uuidString)")
        let dirA = base.appendingPathComponent("a")
        let dirB = base.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let datos = Data((0..<1_500_000).map { UInt8(($0 &* 7) & 0xFF) })
        let orig = dirA.appendingPathComponent("binario.dat")
        let copia = dirB.appendingPathComponent("binario.dat")
        try datos.write(to: orig)
        try datos.write(to: copia)

        let stOrig = try XCTUnwrap(Compresor.EstadoArchivo(ruta: orig.path))
        let stCopiaAntes = try XCTUnwrap(Compresor.EstadoArchivo(ruta: copia.path))
        let union = Clonacion(
            original: .init(ruta: orig.path, tamano: stOrig.tamano, modificado: stOrig.modificado),
            copias: [.init(ruta: copia.path, tamano: stCopiaAntes.tamano, modificado: stCopiaAntes.modificado)]
        )

        var invocado = false
        let res = Clonador.unir(union, antesDeConfirmar: {
            invocado = true
            return false
        })

        XCTAssertTrue(invocado, "antesDeConfirmar debe invocarse antes de confirmar el swap")
        XCTAssertTrue(res.unidas.isEmpty, "Si antesDeConfirmar devuelve false, no debe quedar ninguna copia unida")
        XCTAssertEqual(res.ahorro, 0)
        XCTAssertTrue(res.revertidoPorValidacion)
        XCTAssertFalse(res.sinPermiso)

        let stCopiaDespues = try XCTUnwrap(Compresor.EstadoArchivo(ruta: copia.path))
        XCTAssertEqual(stCopiaDespues.inodo, stCopiaAntes.inodo, "El archivo original debe restaurarse atómicamente con su mismo inodo")
        XCTAssertEqual(stCopiaDespues.modo, stCopiaAntes.modo, "Los permisos originales deben restaurarse")
        XCTAssertEqual(try Data(contentsOf: copia), datos)
    }

    func testAccionesSistemaV380ComandosFijos() {
        let cmdRegistros = DatosDelSistema.AccionSistema.registros.comandoFijo
        XCTAssertTrue(cmdRegistros.contains("--uuidtext"),
                      "AccionSistema.registros debe incluir --uuidtext para vaciar /private/var/db/uuidtext")

        let cmdXcode = DatosDelSistema.AccionSistema.restosXcodeSistema.comandoFijo
        XCTAssertTrue(cmdXcode.contains("! -d /Applications/Xcode.app"))
        XCTAssertTrue(cmdXcode.contains("pkgutil --forget"))
        XCTAssertFalse(cmdXcode.contains("CoreSimulator /Library/Preferences/com.apple.dt.Xcode.plist &&"),
                       "restosXcodeSistema no debe cortocircuitar pkgutil --forget con '&&' tras CoreSimulator")
        if let rangoCoreSim = cmdXcode.range(of: "CoreSimulator"),
           let rangoPkgutil = cmdXcode.range(of: "pkgutil --forget") {
            let entre = String(cmdXcode[rangoCoreSim.upperBound..<rangoPkgutil.lowerBound])
            XCTAssertFalse(entre.trimmingCharacters(in: .whitespaces).hasSuffix("&&"),
                           "Un fallo parcial en CoreSimulator no debe cortocircuitar pkgutil --forget con '&&'")
            XCTAssertTrue(entre.contains("|| true"),
                          "La iteración sobre restos de Xcode debe tolerar fallos parciales ('|| true') antes de pkgutil --forget")
        }

        let cmdDesactivarSleep = DatosDelSistema.AccionSistema.desactivarSleepimage.comandoFijo
        XCTAssertTrue(cmdDesactivarSleep.contains("hibernatemode 0 standby 0"))
        XCTAssertTrue(cmdDesactivarSleep.contains("/private/var/vm/sleepimage"))

        let cmdRestaurarSleep = DatosDelSistema.AccionSistema.restaurarSleepimage.comandoFijo
        XCTAssertTrue(cmdRestaurarSleep.contains("hibernatemode 3 standby 1"))
    }

    func testPlanMaximoExigeOptInParaHuerfanos() {
        var elSeguro = Elemento(
            nombre: "Caché segura",
            detalle: "Se regenera",
            consecuencia: "Ninguna",
            rutas: [tmpDir.appendingPathComponent("cache-segura")],
            tamanosRutas: [100_000_000],
            tamano: 100_000_000,
            categoria: .cachesApps,
            riesgo: .seguro
        )
        elSeguro.marcable = true
        elSeguro.nivel = .normal

        let elOptIn = Elemento(
            nombre: "Restos de AppDesinstalada",
            detalle: "Carpeta huérfana",
            consecuencia: "Va a la Papelera",
            rutas: [tmpDir.appendingPathComponent("restos-app")],
            tamanosRutas: [250_000_000],
            tamano: 250_000_000,
            categoria: .restos,
            riesgo: .revisar
        )

        let elCuidado = Elemento(
            nombre: "Restos con clave",
            detalle: "Contiene datos personales",
            consecuencia: "Puede perder datos",
            rutas: [tmpDir.appendingPathComponent("restos-cuidado")],
            tamanosRutas: [300_000_000],
            tamano: 300_000_000,
            categoria: .restos,
            riesgo: .cuidado
        )

        var elIrreversible = Elemento(
            nombre: "Simulador antiguo",
            detalle: "No pasa por Papelera",
            consecuencia: "Irreversible",
            rutas: [tmpDir.appendingPathComponent("sim")],
            tamanosRutas: [500_000_000],
            tamano: 500_000_000,
            categoria: .restos,
            riesgo: .revisar
        )
        elIrreversible.accion = .eliminarSimulador(udid: "TEST-UDID")

        let plan = PlanMaximo.calcular([elSeguro, elOptIn, elCuidado, elIrreversible])

        XCTAssertEqual(plan.optInHuerfanos.map(\.id), [elOptIn.id])
        XCTAssertTrue(plan.optInHuerfanos.allSatisfy { $0.riesgo != .cuidado && !PlanMaximo.sinPapelera($0) })
        XCTAssertTrue(plan.agresivos.allSatisfy { $0.riesgo != .cuidado && !PlanMaximo.sinPapelera($0) })

        let porDefecto = plan.aLimpiar()
        XCTAssertEqual(porDefecto.map(\.id), [elSeguro.id], "incluirOptIn: false debe preservar el comportamiento seguro por defecto")

        let conOptIn = plan.aLimpiar(incluirOptIn: true)
        XCTAssertEqual(Set(conOptIn.map(\.id)), Set([elSeguro.id, elOptIn.id]),
                       "incluirOptIn: true debe añadir únicamente huérfanos recuperables desde la Papelera")
    }

    func testResultadoMaximoRootCodable() throws {
        let original = ResultadoMaximoRoot(
            ok: true,
            cancelado: false,
            liberadoMedido: 3_456_789_012,
            accionesOk: 4,
            accionesFallidas: 1,
            serviciosQuitados: 2,
            archivosComprimidos: 120,
            archivosClonados: 45,
            cltComprimidos: 310,
            sleepimageDesactivado: true,
            detalles: ["Registros vaciados (--uuidtext)", "CLT comprimido en LZFSE Tipo 12"],
            errores: ["Aviso menor en un elemento"]
        )

        let jsonData = try JSONEncoder().encode(original)
        let base64 = jsonData.base64EncodedString()
        let decodedData = try XCTUnwrap(Data(base64Encoded: base64))
        let decodificado = try JSONDecoder().decode(ResultadoMaximoRoot.self, from: decodedData)

        XCTAssertEqual(decodificado.ok, original.ok)
        XCTAssertEqual(decodificado.cancelado, original.cancelado)
        XCTAssertEqual(decodificado.liberadoMedido, original.liberadoMedido)
        XCTAssertEqual(decodificado.accionesOk, original.accionesOk)
        XCTAssertEqual(decodificado.accionesFallidas, original.accionesFallidas)
        XCTAssertEqual(decodificado.serviciosQuitados, original.serviciosQuitados)
        XCTAssertEqual(decodificado.archivosComprimidos, original.archivosComprimidos)
        XCTAssertEqual(decodificado.archivosClonados, original.archivosClonados)
        XCTAssertEqual(decodificado.cltComprimidos, original.cltComprimidos)
        XCTAssertEqual(decodificado.sleepimageDesactivado, original.sleepimageDesactivado)
        XCTAssertEqual(decodificado.detalles, original.detalles)
        XCTAssertEqual(decodificado.errores, original.errores)
    }
}
