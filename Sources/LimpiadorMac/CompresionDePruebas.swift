import Foundation
import Darwin

/// No se comprime un proyecto temporal entero. Solo se admite una biblioteca con
/// la estructura del gestor y una cadena de directorios privados sin enlaces.
enum BibliotecaDePrueba {
    case node, python, android, gradle, intermedios, distribucion

    var extensiones: Set<String> {
        switch self {
        case .node: return ["js","mjs","cjs","ts","node","wasm","map"]
        case .python: return ["py","pyc","so","dylib","a"]
        case .android: return ["so","jar","dylib","a","pak"]
        case .gradle: return ["jar","class","so","dylib","kotlin_module"]
        case .intermedios: return ["jar","class","so","dex"]
        case .distribucion: return ["img"]
        }
    }

    static let androidSDK = ["sdk/emulator/lib64","sdk/build-tools","sdk/platforms","sdk/platform-tools"]
    static let dependencias = ["gradle/wrapper/dists","gradle/caches/modules-2/files-2.1"]
    static let compilacion = ["project/app/build/intermediates","project/app/build/tmp/kotlin-classes"]

    /// La imagen base que distribuye Google es independiente del disco de datos del AVD.
    /// No admitir discos personales, imágenes dispersas ni subdirectorios.
    static func baseDelSDK(_ ruta: String, en raiz: String, _ s: stat) -> Bool {
        guard Rutas.padre(ruta) == raiz, ["system.img", "vendor.img"].contains(Rutas.nombre(ruta)),
              s.st_flags & UInt32(UF_COMPRESSED) == 0, s.st_nlink == 1,
              s.st_size > 0, Int64(s.st_blocks) * 512 >= s.st_size else { return false }
        return true
    }

    private static func paqueteSDK(_ ruta: String, relativa: String) -> Bool {
        guard relativa.range(of: #"^sdk/system-images/android-[0-9]{2,3}/[a-z0-9_-]+/(arm64-v8a|x86_64)\z"#,
                             options: .regularExpression) != nil,
              propio(ruta + "/package.xml", carpeta: false), propio(ruta + "/source.properties", carpeta: false) else { return false }
        let fd = open(ruta + "/source.properties", O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let archivo = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? archivo.close() }
        guard let datos = try? archivo.read(upToCount: 16_385), datos.count <= 16_384,
              let texto = String(data: datos, encoding: .utf8) else { return false }
        let partes = relativa.split(separator: "/")
        let lineas = Set(texto.components(separatedBy: .newlines))
        return lineas.contains("AndroidVersion.ApiLevel=" + partes[2].dropFirst(8))
            && lineas.contains("SystemImage.TagId=" + partes[3])
            && lineas.contains("SystemImage.Abi=" + partes[4])
    }

    static func imagenesSDK(_ sesion: String) -> [String] {
        var rutas = ["sdk/system-images"]
        for _ in 0..<3 {
            var siguientes: [String] = []
            for rel in rutas {
                let ruta = sesion + "/" + rel
                guard propio(ruta, carpeta: true), Rutas.real(URL(fileURLWithPath: ruta)) == ruta else { continue }
                let hijos = Rutas.hijos(URL(fileURLWithPath: ruta))
                guard siguientes.count + hijos.count <= 128 else { return [] }
                siguientes += hijos.map { rel + "/" + $0.lastPathComponent }
            }
            rutas = siguientes
        }
        return rutas
    }

    static func propio(_ ruta: String, carpeta: Bool) -> Bool {
        var s = stat()
        return lstat(ruta, &s) == 0 && s.st_mode & S_IFMT == (carpeta ? S_IFDIR : S_IFREG)
            && s.st_uid == getuid() && s.st_mode & 0o022 == 0 && s.st_flags & UInt32(SF_DATALESS) == 0
            && (carpeta || (s.st_nlink == 1 && s.st_size > 0))
    }

    static func reconocer(_ ruta: String, sesion: String) -> Self? {
        guard Rutas.padre(sesion) == Rutas.tmp, ruta.hasPrefix(sesion + "/"),
              Rutas.nombre(sesion).range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_.-]{1,127}\z"#, options: .regularExpression) != nil,
              !Evaluador.pareceRespaldo(ruta), !Seguridad.nombreProtegido(Rutas.nombre(sesion)),
              propio(sesion, carpeta: true), Rutas.real(URL(fileURLWithPath: ruta)) == ruta else { return nil }
        let rel = String(ruta.dropFirst(sesion.count + 1))
        var actual = sesion
        for parte in rel.split(separator: "/", omittingEmptySubsequences: false) {
            guard parte != ".", parte != "..", !parte.isEmpty, !Seguridad.nombreProtegido(String(parte)) else { return nil }
            actual += "/" + parte
            guard propio(actual, carpeta: true) else { return nil }
        }
        if SesionAndroidTemporal.reservada(sesion) {
            guard SesionAndroidTemporal.estructuraDeCompresion(sesion) else { return nil }
            if androidSDK.contains(rel) { return .android }
            if paqueteSDK(ruta, relativa: rel) { return .distribucion }
            if compilacion.contains(rel), ["build.gradle", "build.gradle.kts"].contains(where: {
                propio(sesion + "/project/app/" + $0, carpeta: false)
            }), propio(sesion + "/project/app/src/main/AndroidManifest.xml", carpeta: false) { return .intermedios }
            return dependencias.contains(rel) ? .gradle : nil
        }
        if ["frontend/node_modules", "node_modules"].contains(rel),
           propio(Rutas.padre(ruta) + "/package.json", carpeta: false) { return .node }
        if rel == "python", Rutas.hijos(URL(fileURLWithPath: ruta)).contains(where: {
            $0.lastPathComponent.hasSuffix(".dist-info") && propio($0.path, carpeta: true)
                && propio($0.path + "/METADATA", carpeta: false)
        }) { return .python }
        if rel.range(of: #"^\.?venv/lib/python3\.[0-9]{1,2}/site-packages\z"#, options: .regularExpression) != nil,
           propio(sesion + (rel.hasPrefix(".") ? "/.venv" : "/venv") + "/pyvenv.cfg", carpeta: false) {
            return .python
        }
        return nil
    }

    static func inactiva(_ sesion: String, procesos: Procesos) -> Bool {
        guard procesos.fiable, procesos.quienUsa(.carpetaTemporal(nombre: "Pruebas", raiz: sesion)) == nil,
              procesos.quienUsa(.proyecto(nombre: "Pruebas", raiz: sesion)) == nil else { return false }
        return !SesionAndroidTemporal.reservada(sesion) || (!procesos.gradleCompilando && procesos.avds.isEmpty
            && SesionAndroidTemporal.estructuraDeCompresion(sesion))
    }
}

extension Escaner {
    func compresionesDePruebas(_ c: Contexto, ahora: Date = Date()) -> [Elemento] {
        guard c.procesos.fiable else { return [] }
        var resultado: [Elemento] = []
        func agregar(_ comp: Compresion, nombre: String, uso: EnUso, candidatos: [Compresor.Candidato]? = nil) {
            let lista = candidatos ?? Compresor.buscar(comp, abiertos: c.procesos.abiertos, ahora: ahora).candidatos
            let b = Compresor.Busqueda(candidatos: lista)
            guard b.ahorro >= 1_000_000, !b.candidatos.isEmpty else { return }
            let ultimo = lista.map { $0.estado.modificado.s }.max().map { Date(timeIntervalSince1970: TimeInterval($0)) }
            resultado.append(Elemento(
                nombre: "Comprimir \(nombre)",
                detalle: "\(Formato.numero(b.candidatos.count)) archivos de desarrollo en \(Formato.rutaCorta(comp.raices[0])) que ocupan \(Formato.bytes(b.ocupan)).",
                consecuencia: "Se conserva el contenido con compresión transparente LZFSE. Si vuelve la actividad se detiene el siguiente lote.",
                rutas: comp.raices.map { URL(fileURLWithPath: $0) }, tamanoFijo: b.ahorro,
                ultimoUso: ultimo, categoria: .comprimir, riesgo: .seguro, seleccionado: true,
                accion: .comprimir(comp),
                motivos: [.info("archivebox", "Solo archivos estables", "Al menos dos horas sin cambios. Antes de comprimir se vuelven a comprobar la ubicación, la identidad y el uso de cada archivo.")],
                enUso: uso, dueno: nombre, nivel: .maximo, costes: [.tiempoCPU],
                prevision: PrevisionCompresion(b.candidatos.map { .init(ruta: $0.ruta, ahorro: $0.ahorro, estado: $0.estado) }, ocupan: b.ocupan)))
        }
        for raiz in c.indice.tmp where BibliotecaDePrueba.propio(raiz, carpeta: true) {
            var rutas = ["python", "node_modules", "frontend/node_modules"]
            if SesionAndroidTemporal.reservada(raiz) {
                guard SesionAndroidTemporal.permiteComprimirBibliotecas(raiz, procesos: c.procesos) else { continue }
                rutas = BibliotecaDePrueba.androidSDK + BibliotecaDePrueba.dependencias
                    + BibliotecaDePrueba.compilacion + BibliotecaDePrueba.imagenesSDK(raiz)
            } else {
                for v in ["venv/lib", ".venv/lib"] where BibliotecaDePrueba.propio(raiz + "/" + v, carpeta: true)
                    && BibliotecaDePrueba.propio(raiz + "/" + Rutas.padre(v), carpeta: true) {
                    for py in Rutas.hijos(URL(fileURLWithPath: raiz + "/" + v)) where py.lastPathComponent.hasPrefix("python3.") {
                        rutas.append(v + "/" + py.lastPathComponent + "/site-packages")
                    }
                }
            }
            let uso = EnUso.carpetaTemporal(nombre: "Bibliotecas temporales", raiz: raiz)
            for rel in rutas {
                let ruta = raiz + "/" + rel
                guard BibliotecaDePrueba.propio(ruta, carpeta: true),
                      let tipo = BibliotecaDePrueba.reconocer(ruta, sesion: raiz),
                      BibliotecaDePrueba.inactiva(raiz, procesos: c.procesos) else { continue }
                let titulo = tipo == .distribucion ? "imagen base del SDK" : (tipo == .intermedios ? "intermedios" : "bibliotecas")
                agregar(Compresion(raices: [ruta], minDias: 2.0/24, extensiones: tipo.extensiones,
                                   mirarPaquetes: true, sesionTemporal: raiz),
                        nombre: "\(titulo) de \(Rutas.nombre(raiz)) · \(rel)", uso: uso)
            }
        }
        let proyectos = c.indice.repos.union(["Downloads", "Desktop"].flatMap { Rutas.hijos(Rutas.enHome($0)).map(\.path) })
        for proyecto in proyectos.sorted() where proyecto.hasPrefix(Rutas.home.path + "/") {
            let ruta = proyecto + "/.openbot-build"
            let uso = EnUso.proyecto(nombre: Rutas.nombre(proyecto), raiz: proyecto)
            guard BibliotecaDePrueba.propio(ruta, carpeta: true), !Evaluador.pareceRespaldo(ruta),
                  Rutas.real(URL(fileURLWithPath: ruta)) == ruta, Seguridad.sePuedeModificar(URL(fileURLWithPath: ruta)),
                  ["package.json","Cargo.toml","native/Cargo.toml"].contains(where: { BibliotecaDePrueba.propio(proyecto + "/" + $0, carpeta: false) }),
                  c.procesos.quienUsa(uso) == nil else { continue }
            let binarios = Compresion(raices: [ruta], minDias: Escaner.esperaProyecto / 86_400,
                                      extensiones: ["rlib","dylib","rmeta","a","o","bc","node","so","profdata","profraw","wasm"])
            let hasta = ahora.addingTimeInterval(-Escaner.esperaProyecto)
            let informes = PruebasOpenBot.compresionInformes(proyecto, hasta: hasta)
            // Un único recorrido del árbol, aun cuando contiene decenas de miles de .pile.
            // Cada acción queda limitada a su propia lista de archivos inventariados.
            var busqueda = binarios
            if let informes { busqueda.extensiones.formUnion(informes.extensiones) }
            let lista = Compresor.buscar(busqueda, abiertos: c.procesos.abiertos, ahora: ahora).candidatos
            agregar(binarios, nombre: "compilaciones de \(Rutas.nombre(proyecto))", uso: uso,
                    candidatos: lista.filter { !$0.ruta.lowercased().hasSuffix(".json") })
            if let informes {
                agregar(informes, nombre: PruebasOpenBot.informes, uso: uso, candidatos: lista.filter {
                    PruebasOpenBot.esInforme($0.ruta, estado: $0.estado, proyecto: proyecto, hasta: hasta)
                })
            }
        }
        return resultado
    }
}
