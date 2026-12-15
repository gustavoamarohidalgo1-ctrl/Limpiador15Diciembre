import Darwin
import Foundation
import Security

/// Restringe las salidas de OpenBot por ubicación y formato en ambas búsquedas
/// de Compresor. Los directorios de Cargo que se limpian por separado quedan fuera.
struct ProgramaMaximo: Hashable, Sendable {
    enum Tipo: Hashable, Sendable {
        case release, nativo(String), javascript
        case skia(BibliotecaSkia)
        case electron(version: String, inventario: String, firma: Firma)
    }

    enum Firma: Hashable, Sendable {
        case sellada
        case enlazador(Data)
    }

    let tipo: Tipo
    let proyectos: [String]

    var raiz: String {
        let proyecto = proyectos.first ?? ""
        switch tipo {
        case .release: return proyecto + "/native/target/release"
        case .nativo(let arquitectura): return proyecto + "/build/native/darwin-" + arquitectura
        case .javascript: return proyecto + "/out-dev-app/main"
        case .skia(let biblioteca): return biblioteca.raiz(proyecto)
        case .electron(let version, _, _): return version + "/dist/Electron.app"
        }
    }

    var esElectron: Bool {
        if case .electron = tipo { return true }
        return false
    }

    var uso: EnUso {
        if esElectron { return .rutas(nombre: "Caché de Electron de OpenBot", raiz: raiz) }
        let proyecto = proyectos.first ?? ""
        return .proyecto(nombre: Rutas.nombre(proyecto), raiz: proyecto)
    }

    var compresion: Compresion {
        Compresion(raices: [raiz], minDias: Escaner.esperaProyecto / 86_400,
                   apps: esElectron, programaMaximo: self)
    }

    // Se comprueban también ctime y las rutas reales. Una copia con el mtime
    // de origen puede haberse instalado o compilado hace unos segundos.
    static func leer(_ ruta: String, maximo: Int, prefijo: Bool = false,
                             estado: stat? = nil) -> Data? {
        let fd = open(ruta, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        let archivo = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? archivo.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1,
              s.st_uid == getuid(), s.st_flags & UInt32(SF_DATALESS) == 0,
              s.st_size > 0, prefijo || s.st_size <= maximo,
              estado.map({ Compresor.EstadoArchivo(s).sinCambios(desde: .init($0)) }) ?? true
        else { return nil }
        return try? archivo.read(upToCount: maximo)
    }

    static func proyectoValido(_ proyecto: String) -> Bool {
        var dir = stat()
        guard lstat(proyecto, &dir) == 0, dir.st_mode & S_IFMT == S_IFDIR,
              dir.st_uid == getuid(), dir.st_mode & 0o002 == 0,
              !proyecto.split(separator: "/").contains(where: { $0 == ".git" || $0 == "node_modules" }),
              Rutas.real(URL(fileURLWithPath: proyecto)) == proyecto,
              !Evaluador.pareceRespaldo(proyecto),
              let datos = leer(proyecto + "/package.json", maximo: 2_000_000),
              let paquete = (try? JSONSerialization.jsonObject(with: datos)) as? [String: Any],
              paquete["name"] as? String == "openbot",
              let dev = paquete["devDependencies"] as? [String: Any],
              dev["electron"] is String else { return false }
        return true
    }

    private func salidaValida() -> Bool {
        guard let proyecto = proyectos.first, proyectos.count == 1 else { return false }
        switch tipo {
        case .release:
            guard let etiqueta = Self.leer(proyecto + "/native/target/CACHEDIR.TAG", maximo: 4096),
                  etiqueta.starts(with: "Signature: 8a477f597d28d172789f06886806bc55".utf8)
            else { return false }
            return Self.leer(proyecto + "/native/Cargo.toml", maximo: 1_000_000) != nil
        case .nativo(let arquitectura):
            return ["arm64", "x64"].contains(arquitectura)
                && Self.leer(proyecto + "/native/Cargo.toml", maximo: 1_000_000) != nil
        case .javascript:
            return Self.leer(proyecto + "/electron.vite.config.ts", maximo: 1_000_000) != nil
                && Self.leer(raiz + "/index.js", maximo: 16, prefijo: true) != nil
        case .skia(let biblioteca):
            return BibliotecaSkia.verificar(biblioteca.plataforma, en: proyecto) == biblioteca
        case .electron: return false
        }
    }

    static func machO(_ datos: Data, tamano: Int64, biblioteca: Bool) -> Bool {
        guard datos.count == 32 else { return false }
        func campo(_ posicion: Int) -> UInt32 {
            datos.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: posicion, as: UInt32.self).littleEndian }
        }
        // Mach-O de 64 bits, X86_64 o ARM64 y MH_DYLIB o MH_EXECUTE.
        let ordenes = campo(16), bytes = campo(20)
        return campo(0) == 0xfeedfacf && [0x01000007, 0x0100000c].contains(campo(4))
            && campo(12) == (biblioteca ? 6 : 2) && ordenes > 0 && ordenes <= 4096
            && bytes >= ordenes * 8 && Int64(bytes) + 32 < tamano
    }

    func admite(_ ruta: String, en base: String, estado: stat) -> Bool {
        guard base == raiz, ruta.hasPrefix(base + "/"),
              estado.st_mode & S_IFMT == S_IFREG, estado.st_mode & 0o6002 == 0,
              estado.st_uid == getuid(), estado.st_nlink == 1,
              estado.st_flags & UInt32(SF_DATALESS) == 0,
              !Seguridad.nombreProtegido(Rutas.nombre(ruta)),
              Rutas.real(URL(fileURLWithPath: ruta)) == ruta else { return false }
        let relativa = String(ruta.dropFirst(base.count + 1))
        let partes = relativa.components(separatedBy: "/")
        guard partes.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }) else { return false }
        switch tipo {
        case .release, .nativo:
            let biblioteca = relativa.hasSuffix(".dylib")
            guard partes.count == 1, biblioteca || (!relativa.contains(".") && estado.st_mode & 0o111 != 0),
                  let datos = Self.leer(ruta, maximo: 32, prefijo: true, estado: estado)
            else { return false }
            return Self.machO(datos, tamano: estado.st_size, biblioteca: biblioteca)
        case .javascript:
            return (partes.count == 1 || (partes.count == 2 && partes[0] == "chunks"))
                && relativa.hasSuffix(".js")
        case .skia(let biblioteca):
            return biblioteca.admite(partes, ruta: ruta, estado: estado)
        case .electron:
            guard relativa.hasPrefix("Contents/"), !Compresor.esArchivoCriticoDeApp(ruta, raizApp: base),
                  Double(estado.st_ctimespec.tv_sec + 1) <= Date().timeIntervalSince1970 - Escaner.esperaProyecto
            else { return false }
            return relativa.hasPrefix("Contents/Frameworks/") || relativa.hasPrefix("Contents/Resources/")
                || relativa == "Contents/MacOS/Electron"
        }
    }

    func sinActividad(_ procesos: Procesos) -> Bool {
        if case .skia = tipo, procesos.quienUsa(BibliotecaSkia.usoGestores) != nil { return false }
        guard procesos.fiable, !proyectos.isEmpty,
              procesos.quienUsa(uso) == nil,
              procesos.appAbierta(["OpenBot", "com.github.Electron"]) == nil,
              procesos.abiertos.hayAbierto(dentroDe: raiz) == nil else { return false }
        return !esElectron || proyectos.allSatisfy {
            procesos.quienUsa(.proyecto(nombre: "OpenBot", raiz: $0)) == nil
        }
    }

    fileprivate func salidaDisponible(_ procesos: Procesos) -> Bool {
        guard sinActividad(procesos),
              Rutas.real(URL(fileURLWithPath: raiz)) == raiz,
              BibliotecaDePrueba.propio(raiz, carpeta: true),
              compresion.autoriza(URL(fileURLWithPath: raiz)) else { return false }
        return esElectron || salidaValida()
    }

    func vigente(_ comp: Compresion, uso: EnUso?, procesos: Procesos) -> Bool {
        guard comp == compresion, uso == self.uso, salidaDisponible(procesos),
              proyectos.allSatisfy({ $0.hasPrefix(Rutas.home.path + "/") && Self.proyectoValido($0) })
        else { return false }
        if case .electron(let version, _, _) = tipo {
            return Self.electron(version: version, proyectos: proyectos) == self
        }
        return true
    }

    // La distribución de desarrollo de Electron viene firmada por el enlazador
    // sin un sello de recursos de aplicación. Ese caso requiere además verificar
    // el inventario completo del distribuidor local antes y después del lote.
    private static func firmasDeDesarrollo(_ app: String) -> Bool {
        // Los recursos ya se han comprobado individualmente con files.sha256.
        // Verificar también las páginas de código de cada ejecutable y dylib.
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSDoNotValidateResources)
        var fallo = false
        guard let archivos = FileManager.default.enumerator(at: URL(fileURLWithPath: app),
            includingPropertiesForKeys: nil, errorHandler: { _, _ in fallo = true; return false }) else { return false }
        var principal = false
        var entradas = 0
        for case let url as URL in archivos {
            entradas += 1
            var s = stat()
            guard entradas <= 10_000, lstat(url.path, &s) == 0 else { return false }
            guard s.st_mode & S_IFMT == S_IFREG, s.st_mode & 0o111 != 0 || url.pathExtension == "dylib" else { continue }
            var codigo: SecStaticCode?
            guard s.st_uid == getuid(), s.st_nlink == 1, s.st_mode & 0o6002 == 0,
                  Rutas.real(url) == url.path,
                  SecStaticCodeCreateWithPath(url as CFURL, [], &codigo) == errSecSuccess,
                  let codigo, SecStaticCodeCheckValidity(codigo, flags, nil) == errSecSuccess else { return false }
            if url.path == app + "/Contents/MacOS/Electron" { principal = true }
        }
        return principal && !fallo
    }

    private static func firma(_ app: String) -> Firma? {
        var codigo: SecStaticCode?
        var datos: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: app) as CFURL, [], &codigo) == errSecSuccess,
              let codigo,
              SecCodeCopySigningInformation(codigo, SecCSFlags(rawValue: kSecCSSigningInformation), &datos) == errSecSuccess,
              let info = datos as? [String: Any] else { return nil }
        let enlace = SecCodeSignatureFlags.adhoc.rawValue | SecCodeSignatureFlags.linkerSigned.rawValue
        if let flags = info[kSecCodeInfoFlags as String] as? NSNumber, flags.uint32Value == enlace,
           info[kSecCodeInfoIdentifier as String] as? String == "Electron",
           let cdhash = info[kSecCodeInfoUnique as String] as? Data, !cdhash.isEmpty,
           !Rutas.existe(app + "/Contents/_CodeSignature"), !Rutas.existe(app + "/Contents/_MASReceipt"),
           firmasDeDesarrollo(app) {
            return .enlazador(cdhash)
        }
        return FirmaDeCodigo.comprobar(app) == .valida ? .sellada : nil
    }

    static var cache: URL { Rutas.enHome("Library/Caches/OpenBot/electron-dist") }

    static func electron(version: String, proyectos: [String]) -> Self? {
        let url = URL(fileURLWithPath: version)
        let app = version + "/dist/Electron.app"
        let binario = app + "/Contents/MacOS/Electron"
        guard Rutas.padre(version) == cache.path, Rutas.real(url) == version,
              BibliotecaDePrueba.propio(cache.path, carpeta: true),
              BibliotecaDePrueba.propio(version, carpeta: true),
              Rutas.real(URL(fileURLWithPath: binario)) == binario,
              let privado = Privado.consultar(binario), privado.privado > 0, privado.copias <= 1,
              CacheElectronAPFS.comprobar(url) != nil,
              let inventario = Huella.sha256(url.appendingPathComponent("files.sha256")),
              let firma = firma(app) else { return nil }
        return Self(tipo: .electron(version: version, inventario: inventario, firma: firma), proyectos: proyectos)
    }

    func verificarFinal(_ resultado: Compresor.Resultado, procesos: Procesos,
                         errores: inout [String], registro: inout [String]) -> Bool {
        guard case .electron(let version, let inventario, let firmaInicial) = tipo else { return true }
        let url = URL(fileURLWithPath: version)
        // El intercambio cambia ctime. Aquí solo se coteja la integridad, nunca
        // se autoriza un nuevo archivo ni se relaja la edad para comprimir.
        let comprobacion = Date().addingTimeInterval(Escaner.esperaProyecto + 1)
        if Rutas.real(url) == version,
           Huella.sha256(url.appendingPathComponent("files.sha256")) == inventario,
           CacheElectronAPFS.comprobar(url, ahora: comprobacion) != nil,
           Self.firma(raiz) == firmaInicial { return true }
        errores.append("Electron · La comprobación final del inventario o de la firma falló. No se cuenta ahorro.")
        guard sinActividad(procesos), Rutas.real(url) == version,
              Rutas.real(URL(fileURLWithPath: raiz)) == raiz else { return false }
        let vuelta = Compresor.descomprimir(resultado.archivos, raiz: raiz, apps: true)
        registro.append("descomprimido\t\(vuelta.aumento)\t\(raiz) (verificación de Electron)")
        if vuelta.comprimidos != resultado.archivos.count {
            errores.append("Electron · No se pudo deshacer toda la compresión. Revisa la distribución antes de reutilizarla.")
        }
        return false
    }
}

extension Escaner {
    func comprimirProgramasMaximo(_ c: Contexto) -> [Elemento] {
        guard c.procesos.fiable else { return [] }
        let posibles = c.indice.repos.union(Rutas.hijos(Rutas.enHome("Downloads")).map(\.path))
        let proyectos = posibles.filter {
            $0.hasPrefix(Rutas.home.path + "/") && ProgramaMaximo.proyectoValido($0)
        }.sorted()
        guard !proyectos.isEmpty else { return [] }
        var resultado = [Elemento]()
        func agregar(_ programa: ProgramaMaximo, nombre: String) {
            let comp = programa.compresion
            guard programa.salidaDisponible(c.procesos) else { return }
            let b = Compresor.buscar(comp, abiertos: c.procesos.abiertos)
            guard b.ahorro >= 1_000_000 else { return }
            let prevision = PrevisionCompresion(b.candidatos.map {
                .init(ruta: $0.ruta, ahorro: $0.ahorro, estado: $0.estado)
            }, ocupan: b.ocupan)
            let detalle: String
            switch programa.tipo {
            case .skia:
                detalle = "Bibliotecas estáticas de Skia en node_modules. Se conserva la instalación y se comprueban los manifiestos y el archivo de bloqueo."
            case .electron:
                detalle = "Conserva la distribución local de Electron para reinstalar las dependencias. Se verifican sus huellas SHA-256 y la firma antes y después."
            default:
                detalle = "Salidas compiladas de \(Rutas.nombre(programa.proyectos[0])). Se conservan los ejecutables, bibliotecas y código generado en su ubicación."
            }
            resultado.append(Elemento(
                nombre: "Comprimir \(nombre)", detalle: detalle,
                consecuencia: "Se emplea tiempo de procesador para comprimir sin pérdida y comparar los archivos byte a byte.",
                rutas: [URL(fileURLWithPath: programa.raiz)], tamanoFijo: b.ahorro, ultimoUso: b.masReciente,
                categoria: .comprimir, riesgo: .seguro, seleccionado: true, accion: .comprimir(comp),
                motivos: [.bien("archivebox", "Compresión LZFSE", "\(b.candidatos.count) archivos estables desde hace al menos dos horas.")],
                enUso: programa.uso, dueno: "OpenBot", nivel: .maximo, costes: [.tiempoCPU], prevision: prevision))
        }
        for proyecto in proyectos {
            let nombre = Rutas.nombre(proyecto)
            agregar(.init(tipo: .release, proyectos: [proyecto]), nombre: "binarios de Rust de \(nombre)")
            for arquitectura in ["arm64", "x64"] {
                agregar(.init(tipo: .nativo(arquitectura), proyectos: [proyecto]), nombre: "programas nativos de \(nombre) · \(arquitectura)")
            }
            agregar(.init(tipo: .javascript, proyectos: [proyecto]), nombre: "JavaScript generado de \(nombre)")
            if c.procesos.quienUsa(.proyecto(nombre: nombre, raiz: proyecto)) == nil,
               c.procesos.quienUsa(BibliotecaSkia.usoGestores) == nil {
                for plataforma in BibliotecaSkia.Plataforma.allCases {
                    guard let paquete = BibliotecaSkia.verificar(plataforma, en: proyecto) else { continue }
                    agregar(.init(tipo: .skia(paquete), proyectos: [proyecto]),
                            nombre: "Skia de \(nombre) para \(plataforma.nombre)")
                }
            }
        }
        if BibliotecaDePrueba.propio(ProgramaMaximo.cache.path, carpeta: true),
           Rutas.real(ProgramaMaximo.cache) == ProgramaMaximo.cache.path,
           c.procesos.appAbierta(["OpenBot", "com.github.Electron"]) == nil {
            for v in Rutas.hijos(ProgramaMaximo.cache) {
                if let programa = ProgramaMaximo.electron(version: v.path, proyectos: proyectos) {
                    agregar(programa, nombre: "la caché de Electron de OpenBot · \(v.lastPathComponent)")
                }
            }
        }
        return resultado
    }
}
