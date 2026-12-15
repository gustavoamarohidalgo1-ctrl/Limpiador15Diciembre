import CryptoKit
import Darwin
import Foundation
import zlib

extension Escaner {
    func cargoVerificado(_ c: Contexto) -> [Elemento] {
        let proyectos = Set(c.indice.artefactos.filter { $0.tipo == .cargo }.map { Rutas.padre($0.ruta) })
            .union(c.indice.repos)
        return CargoVerificado.candidatos(registro: Rutas.enHome(".cargo/registry"), proyectos: proyectos,
                                           procesos: c.procesos)
    }
}

/// Una copia expandida de crates.io es prescindible si el proyecto conserva
/// el bloqueo y la caché conserva el mismo paquete completo, byte por byte.
/// Jamás ejecutar Cargo ni extraer archivos o rutas procedentes del tar.
enum CargoVerificado {
    static let nombre = "Paquetes de Cargo con copia local verificada"
    static let uso = EnUso.programas(nombre: "Rust / Cargo",
        ejecutables: ["cargo", "rustc", "rustup", "rust-analyzer", "rustdoc", "clippy-driver", "cargo-clippy"])
    private static let espera: TimeInterval = 7200
    private static let limiteArchivo = 16 * 1024 * 1024
    private static let limiteTar = 72 * 1024 * 1024

    private static func leer(_ ruta: String, hasta: Date, maximo: Int = limiteArchivo) -> Data? {
        let fd = open(ruta, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? h.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              valido(st, hasta: hasta), st.st_size >= 0, st.st_size <= maximo else { return nil }
        if st.st_size == 0 { return Data() }
        guard let datos = try? h.read(upToCount: Int(st.st_size)), datos.count == st.st_size else { return nil }
        return datos
    }

    private static func valido(_ s: stat, hasta: Date) -> Bool {
        s.st_uid == getuid() && s.st_flags & UInt32(SF_DATALESS) == 0 &&
            Double(max(s.st_mtimespec.tv_sec, s.st_ctimespec.tv_sec) + 1) <= hasta.timeIntervalSince1970
    }

    private static func sha(_ datos: Data) -> String {
        SHA256.hash(data: datos).map { String(format: "%02x", $0) }.joined()
    }

    /// Solo bloques completos generados por Cargo y el registro público. Otros
    /// formatos, repositorios privados y dependencias por ruta quedan excluidos.
    static func bloqueo(_ datos: Data) -> [String: String] {
        guard let texto = String(data: datos, encoding: .utf8) else { return [:] }
        var r = [String: String]()
        for bloque in texto.components(separatedBy: "[[package]]\n").dropFirst() {
            let filas = bloque.split(separator: "\n", maxSplits: 4)
            guard filas.count >= 4, filas[2] == #"source = "registry+https://github.com/rust-lang/crates.io-index""#
            else { continue }
            func campo(_ i: Int, _ nombre: String) -> String? {
                let inicio = nombre + " = \""
                guard filas[i].hasPrefix(inicio), filas[i].hasSuffix("\"") else { return nil }
                return String(filas[i].dropFirst(inicio.count).dropLast())
            }
            guard let paquete = campo(0, "name"), let version = campo(1, "version"), let huella = campo(3, "checksum"),
                  huella.utf8.count == 64, huella.allSatisfy(\.isHexDigit),
                  paquete.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil,
                  version.range(of: #"^[0-9][0-9a-zA-Z.+_-]*$"#, options: .regularExpression) != nil else { continue }
            let id = paquete + "-" + version
            if let otra = r[id], otra != huella { return [:] }
            r[id] = huella
        }
        return r
    }

    /// El tamaño final de gzip sirve para acotar la memoria. inflate comprueba
    /// CRC y longitud. Rechazar concatenaciones y bytes sobrantes.
    static func descomprimir(_ datos: Data) -> [UInt8]? {
        guard datos.count > 18, datos.count <= limiteArchivo else { return nil }
        let n = datos.suffix(4).reversed().reduce(0) { $0 * 256 + Int($1) }
        guard n >= 1536, n <= limiteTar, n % 512 == 0 else { return nil }
        var flujo = z_stream()
        guard inflateInit2_(&flujo, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&flujo) }
        var salida = [UInt8](repeating: 0, count: n + 1)
        let ok = datos.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Bool in
            salida.withUnsafeMutableBufferPointer { dst in
                flujo.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: UInt8.self).baseAddress)
                flujo.avail_in = uInt(src.count)
                flujo.next_out = dst.baseAddress
                flujo.avail_out = uInt(dst.count)
                return inflate(&flujo, Z_FINISH) == Z_STREAM_END && flujo.avail_in == 0 && flujo.avail_out == 1
            }
        }
        guard ok else { return nil }
        salida.removeLast()
        return salida
    }

    /// Subconjunto conservador de tar. No admitir enlaces, metadatos PAX,
    /// directorios vacíos, nombres ambiguos ni entradas dobles. Solo en Cargo
    /// se admite una cabecera GNU L seguida de su archivo regular.
    /// Maven también declara los directorios padre, a veces más de una vez.
    /// Cargo sigue rechazando todos los encabezados de directorio.
    static func inventario(_ tar: [UInt8], paquete: String, admitirDirectorios: Bool = false) -> [String: Range<Int>]? {
        var entradas: [String: Range<Int>] = [:]
        var carpetas = Set<String>()
        var rutaLarga: String?
        var i = 0
        while i + 512 <= tar.count {
            let cabecera = tar[i..<(i + 512)]
            if cabecera.allSatisfy({ $0 == 0 }) {
                guard rutaLarga == nil, i + 1024 <= tar.count, !entradas.isEmpty, tar[i...].allSatisfy({ $0 == 0 }),
                      carpetas.allSatisfy({ dir in entradas.keys.contains { $0.hasPrefix(dir) } }) else { return nil }
                return entradas
            }
            func octal(_ campo: Range<Int>) -> Int? {
                let bytes = tar[(i + campo.lowerBound)..<(i + campo.upperBound)]
                let digitos = bytes.prefix { $0 >= 48 && $0 <= 55 }
                guard !digitos.isEmpty, bytes.dropFirst(digitos.count).allSatisfy({ $0 == 0 || $0 == 32 }) else { return nil }
                return digitos.reduce(0) { 8 * $0 + Int($1 - 48) }
            }
            let directorio = admitirDirectorios && tar[i + 156] == 53
            let largo = !admitirDirectorios && tar[i + 156] == 76
            guard entradas.count < 20_000, largo || directorio || tar[i + 156] == 48 || tar[i + 156] == 0,
                  tar[(i + 345)..<(i + 500)].allSatisfy({ $0 == 0 }),
                  let bytes = octal(124..<136), bytes <= limiteArchivo, bytes <= tar.count - i - 512,
                  let suma = octal(148..<156),
                  suma == cabecera.enumerated().reduce(0, { $0 + ((148..<156).contains($1.offset) ? 32 : Int($1.element)) })
            else { return nil }
            let campo = cabecera.prefix(100)
            if largo || rutaLarga != nil {
                guard tar[(i + 257)..<(i + 265)].elementsEqual("ustar  \0".utf8),
                      tar[(i + 157)..<(i + 257)].allSatisfy({ $0 == 0 }) else { return nil }
            }
            if largo {
                let marca = "././@LongLink".utf8
                let inicio = i + 512, fin = inicio + bytes, siguiente = inicio + ((bytes + 511) / 512) * 512
                guard rutaLarga == nil, (102...1024).contains(bytes), siguiente + 512 <= tar.count,
                      campo.starts(with: marca), campo.dropFirst(marca.count).allSatisfy({ $0 == 0 }),
                      tar[(fin - 1)..<siguiente].allSatisfy({ $0 == 0 }),
                      !tar[inicio..<(fin - 1)].contains(0),
                      let larga = String(bytes: tar[inicio..<(fin - 1)], encoding: .utf8) else { return nil }
                rutaLarga = larga
                i = siguiente
                continue
            }
            let ruta: String
            if let larga = rutaLarga {
                guard tar[i + 156] == 48, campo.elementsEqual(larga.utf8.prefix(100)) else { return nil }
                ruta = larga
                rutaLarga = nil
            } else {
                let crudo = campo.prefix(while: { $0 != 0 })
                guard campo.dropFirst(crudo.count).allSatisfy({ $0 == 0 }),
                      let corta = String(bytes: crudo, encoding: .utf8) else { return nil }
                ruta = corta
            }
            guard ruta.hasPrefix(paquete + "/") else { return nil }
            let nombre = String(ruta.dropFirst(paquete.count + 1))
            if directorio {
                guard bytes == 0, carpetas.count < 128, nombre.hasSuffix("/"),
                      nombre.dropLast().split(separator: "/", omittingEmptySubsequences: false)
                        .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }) else { return nil }
                carpetas.insert(nombre)
                i += 512
                continue
            }
            guard !nombre.isEmpty, !nombre.contains("\\"), nombre != ".cargo-ok", entradas[nombre] == nil,
                  nombre.components(separatedBy: "/").allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
            i += 512
            entradas[nombre] = i..<(i + bytes)
            i += ((bytes + 511) / 512) * 512
        }
        return nil
    }

    struct Verificacion {
        let bytes: Int64
        let cambio: Date
        let copia: CopiaExigida
    }

    static func verificar(_ carpeta: URL, archivo: String, huella: String, ahora: Date) -> Verificacion? {
        let hasta = ahora.addingTimeInterval(-espera)
        guard let paquete = leer(archivo, hasta: hasta), sha(paquete) == huella,
              let tar = descomprimir(paquete), var archivos = inventario(tar, paquete: carpeta.lastPathComponent),
              archivos["Cargo.toml"] != nil, Rutas.real(carpeta) == carpeta.path,
              let raiz = strdup(carpeta.path) else { return nil }
        defer { free(raiz) }
        var argv: [UnsafeMutablePointer<CChar>?] = [raiz, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return nil }
        defer { fts_close(fts) }
        var bytes: Int64 = 0, ultimo = 0, marca = false, vistos = 0
        var directorios = Set<String>()
        for nombre in archivos.keys {
            var padre = nombre[...]
            while let corte = padre.lastIndex(of: "/") {
                padre = padre[..<corte]
                directorios.insert(String(padre))
            }
        }
        while true {
            errno = 0
            guard let e = fts_read(fts) else {
                guard errno == 0, marca, archivos.isEmpty, directorios.isEmpty, bytes > 0 else { return nil }
                return Verificacion(bytes: bytes, cambio: Date(timeIntervalSince1970: Double(ultimo)),
                    copia: CopiaExigida(ruta: archivo, de: carpeta.path, tamano: Int64(paquete.count), huella: huella))
            }
            let tipo = Int32(e.pointee.fts_info)
            if tipo == FTS_DP { continue }
            vistos += 1
            guard vistos <= 40_000, tipo == FTS_F || tipo == FTS_D else { return nil }
            let s = e.pointee.fts_statp.pointee
            let ruta = String(cString: e.pointee.fts_path)
            guard valido(s, hasta: hasta), !Seguridad.nombreProtegido(Rutas.nombre(ruta)) else { return nil }
            // El módulo de la API de copias de SQLite también debe coincidir
            // byte a byte con su .crate. Los directorios siguen protegidos.
            if Evaluador.pareceRespaldo(ruta) {
                guard tipo == FTS_F, carpeta.lastPathComponent.hasPrefix("rusqlite-"),
                      ruta == carpeta.path + "/src/backup.rs" else { return nil }
            }
            ultimo = max(ultimo, Int(s.st_ctimespec.tv_sec), Int(s.st_mtimespec.tv_sec))
            if e.pointee.fts_level == 0 { continue }
            let relativa = String(ruta.dropFirst(carpeta.path.count + 1))
            if tipo == FTS_D {
                guard directorios.remove(relativa) != nil else { return nil }
                continue
            }
            guard let datos = leer(ruta, hasta: hasta), s.st_nlink == 1 else { return nil }
            if relativa == ".cargo-ok" {
                guard !marca, datos == Data(#"{"v":1}"#.utf8) || datos == Data("ok".utf8) else { return nil }
                marca = true
            } else {
                guard let rango = archivos.removeValue(forKey: relativa), datos.elementsEqual(tar[rango]) else { return nil }
            }
            if s.st_flags & UInt32(UF_COMPRESSED) == 0, let p = Privado.consultar(ruta) {
                bytes += min(Int64(s.st_blocks) * 512, max(0, p.privado))
            }
        }
    }

    static func candidatos(registro: URL, proyectos: Set<String>, procesos: Procesos, ahora: Date = Date()) -> [Elemento] {
        guard procesos.fiable, procesos.quienUsa(uso) == nil, Rutas.existe(registro),
              Rutas.real(registro) == registro.path else { return [] }
        let indices = Rutas.hijos(registro.appendingPathComponent("src")).filter {
            $0.lastPathComponent.range(of: #"^index\.crates\.io-[0-9a-f]{16}$"#, options: .regularExpression) != nil
                && Rutas.real($0) == $0.path
        }
        guard !indices.isEmpty else { return [] }
        var referencias: [String: (String, CopiaExigida)] = [:]
        for raiz in proyectos.sorted().prefix(128) where Rutas.existe(raiz + "/Cargo.toml") {
            let ruta = raiz + "/Cargo.lock"
            guard !Evaluador.pareceRespaldo(raiz),
                  procesos.quienUsa(.proyecto(nombre: "Cargo", raiz: raiz)) == nil,
                  let datos = leer(ruta, hasta: ahora, maximo: 2_000_000) else { continue }
            let copia = CopiaExigida(ruta: ruta, de: "", tamano: Int64(datos.count), huella: sha(datos))
            for (paquete, hash) in bloqueo(datos) { referencias[paquete] = (hash, copia) }
        }
        guard !referencias.isEmpty else { return [] }
        var el = Elemento(nombre: nombre,
            detalle: "Fuentes extraídas de crates.io que coinciden con los paquetes locales y el archivo Cargo.lock.",
            consecuencia: "Cargo volverá a extraerlas de los archivos .crate conservados cuando vuelvas a compilar.",
            rutas: [], categoria: .desarrollo, riesgo: .seguro, seleccionado: true,
            motivos: [.bien("checkmark.shield", "Copia local verificada", "Cada archivo coincide con su paquete y lleva al menos dos horas sin cambios.")],
            enUso: uso, dueno: "Rust", nivel: .maximo, costes: [.tiempoCPU])
        var bloqueos = Set<String>(), presupuesto = 512 * 1024 * 1024
        for indice in indices.prefix(4) {
            let cache = registro.appendingPathComponent("cache").appendingPathComponent(indice.lastPathComponent)
            for carpeta in Rutas.hijos(indice).sorted(by: { $0.path < $1.path }).prefix(2000) {
                let id = carpeta.lastPathComponent
                guard let (huella, prueba) = referencias[id], Seguridad.sePuedeBorrar(carpeta) else { continue }
                let archivo = cache.appendingPathComponent(id + ".crate").path
                var st = stat()
                guard lstat(archivo, &st) == 0, st.st_size > 0, st.st_size <= limiteArchivo else { continue }
                presupuesto -= Int(st.st_size)
                if presupuesto < 0 { break }
                guard let v = verificar(carpeta, archivo: archivo, huella: huella, ahora: ahora) else { continue }
                el.rutas.append(carpeta)
                el.tamanosRutas.append(v.bytes)
                el.copiasExigidas.append(v.copia)
                if bloqueos.insert(prueba.ruta).inserted {
                    el.copiasExigidas.append(.init(ruta: prueba.ruta, de: carpeta.path, tamano: prueba.tamano, huella: prueba.huella))
                }
                el.cambioAnalizado = max(el.cambioAnalizado ?? v.cambio, v.cambio)
            }
        }
        el.ultimoUso = el.cambioAnalizado
        return el.rutas.isEmpty ? [] : [el]
    }

    static func permite(_ el: Elemento, maximo: Bool, procesos: Procesos) -> Bool {
        guard el.nombre == nombre else { return true }
        guard maximo, procesos.fiable, procesos.quienUsa(uso) == nil, procesos.quienUsa(el) == nil,
              el.riesgo == .seguro, el.nivel == .maximo, el.marcable, !el.rutas.isEmpty else { return false }
        let bloqueos = el.copiasExigidas.filter { $0.ruta.hasSuffix("/Cargo.lock") }
        guard !bloqueos.isEmpty, bloqueos.allSatisfy({ copia in
            let raiz = Rutas.padre(copia.ruta)
            return procesos.quienUsa(.proyecto(nombre: "Cargo", raiz: raiz)) == nil && copia.sigueIgual
        }) else { return false }
        // Además de los límites de ctime de BorradoVerificado, repetir la
        // comparación íntegra, incluso si se restauraron las fechas de los archivos.
        let ahora = Date()
        return el.rutas.allSatisfy { carpeta in
            guard let copia = el.copiasExigidas.first(where: { $0.de == carpeta.path && $0.ruta.hasSuffix(".crate") }),
                  let v = verificar(carpeta, archivo: copia.ruta, huella: copia.huella, ahora: ahora) else { return false }
            return v.copia == copia
        }
    }
}
