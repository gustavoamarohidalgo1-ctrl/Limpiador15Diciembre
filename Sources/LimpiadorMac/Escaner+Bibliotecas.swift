import CryptoKit
import Darwin
import Foundation

/// Compresión sin pérdida de paquetes nativos instalados. El bloqueo describe
/// la versión, nunca las rutas que se recorren. Los binarios de macOS quedan fuera.
struct BibliotecaSkia: Hashable, Sendable {
    enum Plataforma: String, CaseIterable, Sendable {
        case android
        case ios = "apple-ios"
        case tvos = "apple-tvos"

        var nombre: String {
            switch self {
            case .android: return "Android"
            case .ios: return "iOS"
            case .tvos: return "tvOS"
            }
        }

        var paquete: String { "react-native-skia-" + rawValue }

        func acepta(_ partes: [String]) -> Bool {
            guard let ultimo = partes.last, ultimo.hasSuffix(".a") else { return false }
            let nombre = String(ultimo.dropLast(2))
            let comunes = ["libskia", "libskottie", "libskparagraph", "libsksg", "libskshaper", "libskunicode_core", "libsvg"]
            if self == .android {
                return partes.count == 2 && ["arm64-v8a", "armeabi-v7a", "x86", "x86_64"].contains(partes[0])
                    && (comunes.contains(nombre) || ["libjsonreader", "libskunicode_icu"].contains(nombre))
            }
            let base = (self == .ios ? "ios" : "tvos") + "-arm64_arm64e"
            return partes.count == 3 && partes[0] == nombre + ".xcframework"
                && [base, base + "_x86_64-simulator"].contains(partes[1])
                && (comunes.contains(nombre) || nombre == "libskunicode_libgrapheme")
        }
    }

    static let usoGestores = EnUso.programas(nombre: "Bun", ejecutables: ["bun", "bunx", "bun-debug"])
    let plataforma: Plataforma
    private let huellas: [Data]

    func raiz(_ proyecto: String) -> String {
        proyecto + "/node_modules/" + plataforma.paquete + "/libs"
    }

    static func verificar(_ plataforma: Plataforma, en proyecto: String) -> Self? {
        let modulos = proyecto + "/node_modules"
        let nombre = plataforma.paquete
        let paquete = modulos + "/" + nombre
        // La ruta habitual de Bun ya incluye todos los archivos privados de
        // estas instalaciones. Reservarlos para esa ruta aunque se desmarque.
        guard OptimizacionBun.bloqueo(modulos) == nil, ProgramaMaximo.proyectoValido(proyecto),
              Escaner.bloqueoNode(modulos, raiz: proyecto),
              [proyecto + "/package.json", proyecto + "/bun.lock"].allSatisfy({
                  guard let estado = Compresor.EstadoArchivo(ruta: $0) else { return false }
                  return estado.esRegular && estado.modo & 0o6002 == 0 && estado.enlaces == 1 && estado.dueno == getuid()
              }),
              [modulos, paquete, paquete + "/libs"].allSatisfy({
                  BibliotecaDePrueba.propio($0, carpeta: true) && Rutas.real(URL(fileURLWithPath: $0)) == $0
              }),
              BibliotecaDePrueba.propio(paquete + "/package.json", carpeta: false),
              let principal = ProgramaMaximo.leer(proyecto + "/package.json", maximo: 2_000_000),
              let lock = ProgramaMaximo.leer(proyecto + "/bun.lock", maximo: 16_000_000),
              let manifiesto = ProgramaMaximo.leer(paquete + "/package.json", maximo: 1_000_000),
              let datos = (try? JSONSerialization.jsonObject(with: manifiesto)) as? [String: Any],
              datos["name"] as? String == nombre, let version = datos["version"] as? String,
              version.first?.isNumber == true,
              let bloqueo = (try? JSONSerialization.jsonObject(with: lock, options: [.json5Allowed])) as? [String: Any],
              let paquetes = bloqueo["packages"] as? [String: Any],
              let entrada = paquetes[nombre] as? [Any],
              entrada.first as? String == nombre + "@" + version,
              let firma = entrada.last as? String, firma.hasPrefix("sha512-"),
              Data(base64Encoded: String(firma.dropFirst(7)))?.count == 64 else { return nil }
        return Self(plataforma: plataforma, huellas: [principal, lock, manifiesto].map { Data(SHA256.hash(data: $0)) })
    }

    func admite(_ partes: [String], ruta: String, estado: stat) -> Bool {
        guard plataforma.acepta(partes), estado.st_mode & 0o6133 == 0,
              estado.st_flags & UInt32(UF_COMPRESSED) == 0,
              let bloques = Privado.consultar(ruta), bloques.copias <= 1,
              bloques.privado == Int64(estado.st_blocks) * 512,
              let cabecera = ProgramaMaximo.leer(ruta, maximo: 8, prefijo: true, estado: estado) else { return false }
        if plataforma == .android { return cabecera == Data("!<arch>\n".utf8) }
        // Archivo universal Apple con una entrada por arquitectura.
        let cantidad: UInt8 = partes[1].hasSuffix("-simulator") ? 3 : 2
        return cabecera == Data([0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, cantidad])
    }
}
