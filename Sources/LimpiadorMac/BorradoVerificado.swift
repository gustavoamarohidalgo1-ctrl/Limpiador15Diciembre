import Darwin
import Foundation

/// Inventario efímero de una sola raíz de borrado definitivo. El control de nombres
/// se completa antes del primer cambio. Al ejecutar se trabaja desde directorios
/// abiertos sin seguir enlaces y solo se retiran las entradas inspeccionadas.
final class BorradoVerificado {
    enum Fallo: String, Error {
        case protegida = "Contiene una ruta protegida."
        case cambio = "El contenido cambió desde el análisis."
        case incompleto = "No pude verificar todo el contenido."
        case enUso = "No pude confirmar que todo siga libre."
        case cancelado = "Se detuvo la limpieza."
        case copia = "La copia que había que conservar cambió o ya no está."
        case retirada = "No pude retirar una entrada comprobada."
    }

    private struct Nodo {
        let nombre: String
        let inodo: ino_t
        let tipo: mode_t
        let cambio: timespec
        let hijos: [Nodo]

        func coincide(_ s: stat, disco: dev_t, comprobarCambio: Bool = true) -> Bool {
            s.st_dev == disco && s.st_ino == inodo && s.st_mode & S_IFMT == tipo
                && (!comprobarCambio || (s.st_ctimespec.tv_sec == cambio.tv_sec && s.st_ctimespec.tv_nsec == cambio.tv_nsec))
        }
    }

    private static let abrirDirectorio = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private let padre: Int32
    private let raiz: Nodo
    private let disco: dev_t
    private let ruta: String
    private(set) var retirados = 0

    deinit { close(padre) }

    init(_ url: URL, analizado: Date, cancelado: () -> Bool = { false }) throws {
        guard Seguridad.sePuedeBorrar(url) else { throw Fallo.protegida }
        let base = url.deletingLastPathComponent().path
        // Los alias de macOS son válidos, pero nunca atravesar un padre que se ha
        // convertido en un enlace dentro del proyecto o de una caché.
        let alias = ["/var", "/tmp", "/etc"].contains { base == $0 || base.hasPrefix($0 + "/") }
        let fisica = alias ? "/private" + base : base
        let fd = open(fisica, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Fallo.incompleto }
        do {
            var s = stat()
            guard fstat(fd, &s) == 0 else { throw Fallo.incompleto }
            var cantidad = 0
            let nodo = try Self.inspeccionar(url.lastPathComponent, en: fd, disco: s.st_dev,
                                             limite: analizado.timeIntervalSince1970, nivel: 0,
                                             cantidad: &cantidad, cancelado: cancelado)
            padre = fd
            disco = s.st_dev
            raiz = nodo
            ruta = url.path
        } catch {
            close(fd)
            throw error
        }
    }

    private static func inspeccionar(_ nombre: String, en fd: Int32, disco: dev_t, limite: TimeInterval,
                                     nivel: Int, cantidad: inout Int, cancelado: () -> Bool) throws -> Nodo {
        // Cualquier exceso de tamaño o profundidad deja la raíz entera sin tocar.
        guard nivel < 128, cantidad < 1_000_000 else { throw Fallo.incompleto }
        if cantidad % 128 == 0 && cancelado() { throw Fallo.cancelado }
        cantidad += 1
        guard !nombre.isEmpty, nombre != ".", nombre != "..", !nombre.contains("/"),
              !Seguridad.nombreProtegido(nombre),
              nombre.lowercased() != "keychains" else { throw Fallo.protegida }
        var s = stat()
        guard fstatat(fd, nombre, &s, AT_SYMLINK_NOFOLLOW) == 0,
              s.st_dev == disco, s.st_flags & UInt32(SF_DATALESS) == 0 else { throw Fallo.incompleto }
        let tipo = s.st_mode & S_IFMT
        guard tipo == S_IFDIR || tipo == S_IFREG || tipo == S_IFLNK else { throw Fallo.incompleto }
        // ctime detecta entradas añadidas con mtime antiguo y sustituciones del mismo segundo.
        let cambio = s.st_ctimespec
        guard Double(cambio.tv_sec) + Double(cambio.tv_nsec) / 1e9 <= limite else { throw Fallo.cambio }
        var hijos: [Nodo] = []
        if tipo == S_IFDIR {
            let dir = openat(fd, nombre, abrirDirectorio)
            guard dir >= 0 else { throw Fallo.incompleto }
            guard let listado = fdopendir(dir) else { close(dir); throw Fallo.incompleto }
            defer { closedir(listado) }
            var actual = stat()
            guard fstat(dir, &actual) == 0, actual.st_dev == disco, actual.st_ino == s.st_ino else { throw Fallo.cambio }
            while true {
                errno = 0
                guard let entrada = readdir(listado) else {
                    if errno != 0 { throw Fallo.incompleto }
                    break
                }
                let longitud = Int(entrada.pointee.d_namlen)
                let hijo = withUnsafeBytes(of: &entrada.pointee.d_name) {
                    String(bytes: $0.prefix(longitud), encoding: .utf8)
                }
                guard let hijo else { throw Fallo.incompleto }
                if hijo == "." || hijo == ".." { continue }
                hijos.append(try inspeccionar(hijo, en: dir, disco: disco, limite: limite, nivel: nivel + 1,
                                              cantidad: &cantidad, cancelado: cancelado))
            }
            guard fstat(dir, &actual) == 0, actual.st_ctimespec.tv_sec == cambio.tv_sec,
                  actual.st_ctimespec.tv_nsec == cambio.tv_nsec else { throw Fallo.cambio }
        }
        return Nodo(nombre: nombre, inodo: s.st_ino, tipo: tipo, cambio: cambio, hijos: hijos)
    }

    /// Cargo crea .cargo-ok al terminar de extraer el paquete. Si se interrumpe
    /// la retirada, no debe quedar un árbol parcial marcado como completo.
    /// Solo aplica a la raíz con su copia .crate acreditada por CargoVerificado.
    private func esPaqueteCargo(_ copias: [CopiaExigida]?) -> Bool {
        guard let copias else { return false }
        let indice = Rutas.padre(ruta)
        let fuentes = Rutas.padre(indice)
        guard fuentes.hasSuffix("/.cargo/registry/src"),
              Rutas.nombre(indice).range(of: #"^index\.crates\.io-[0-9a-f]{16}$"#, options: .regularExpression) != nil
        else { return false }
        let archivo = Rutas.padre(fuentes) + "/cache/" + Rutas.nombre(indice) + "/" + raiz.nombre + ".crate"
        return copias.contains { $0.de == ruta && $0.ruta == archivo }
    }

    func ejecutar(copias necesarias: [String: [CopiaExigida]], cancelado: () -> Bool, sigueLibre: () -> Bool) throws {
        // Quitar el primer nombre de un enlace físico actualiza el ctime de sus hermanos.
        // Aceptar únicamente la transición que observamos en el descriptor del mismo inodo.
        var cambiosPropios = [ino_t: timespec]()
        func retirar(_ nodo: Nodo, en fd: Int32, rutaActual: String) throws {
            if cancelado() { throw Fallo.cancelado }
            if retirados % 128 == 0 && !sigueLibre() { throw Fallo.enUso }
            if let grupo = necesarias[rutaActual], !grupo.allSatisfy(\.sigueIgual) { throw Fallo.copia }
            var actual = stat()
            let esperado = cambiosPropios[nodo.inodo] ?? nodo.cambio
            guard fstatat(fd, nodo.nombre, &actual, AT_SYMLINK_NOFOLLOW) == 0,
                  nodo.coincide(actual, disco: disco, comprobarCambio: false),
                  actual.st_ctimespec.tv_sec == esperado.tv_sec,
                  actual.st_ctimespec.tv_nsec == esperado.tv_nsec else { throw Fallo.cambio }
            let esCarpeta = nodo.tipo == S_IFDIR
            if esCarpeta {
                let dir = openat(fd, nodo.nombre, Self.abrirDirectorio)
                guard dir >= 0 else { throw Fallo.cambio }
                defer { close(dir) }
                guard fstat(dir, &actual) == 0, nodo.coincide(actual, disco: disco) else { throw Fallo.cambio }
                var hijos = nodo.hijos
                if rutaActual == ruta && esPaqueteCargo(necesarias[ruta]) {
                    guard let marca = hijos.firstIndex(where: { $0.nombre == ".cargo-ok" }),
                          hijos[marca].tipo == S_IFREG else { throw Fallo.cambio }
                    hijos.swapAt(0, marca)
                }
                for hijo in hijos {
                    let destino = necesarias.isEmpty ? "" : rutaActual + "/" + hijo.nombre
                    try retirar(hijo, en: dir, rutaActual: destino)
                }
                // Al retirar hijos cambió el ctime del directorio. Comprobar la identidad
                // y exigir que esté vacío, sin volver a enumerar ni borrar altas nuevas.
                guard fstatat(fd, nodo.nombre, &actual, AT_SYMLINK_NOFOLLOW) == 0,
                      nodo.coincide(actual, disco: disco, comprobarCambio: false) else { throw Fallo.cambio }
            }
            var enlace: Int32 = -1
            defer { if enlace >= 0 { close(enlace) } }
            if nodo.tipo == S_IFREG && actual.st_nlink > 1 {
                enlace = openat(fd, nodo.nombre, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                var previa = stat()
                guard enlace >= 0, fstat(enlace, &previa) == 0,
                      nodo.coincide(previa, disco: disco, comprobarCambio: false),
                      previa.st_ctimespec.tv_sec == esperado.tv_sec, previa.st_ctimespec.tv_nsec == esperado.tv_nsec
                else { throw Fallo.cambio }
            }
            guard unlinkat(fd, nodo.nombre, esCarpeta ? AT_REMOVEDIR : 0) == 0 else { throw Fallo.retirada }
            retirados += 1
            if enlace >= 0 {
                var posterior = stat()
                guard fstat(enlace, &posterior) == 0, posterior.st_nlink == actual.st_nlink - 1,
                      posterior.st_size == actual.st_size, posterior.st_mode == actual.st_mode,
                      posterior.st_uid == actual.st_uid, posterior.st_gid == actual.st_gid,
                      posterior.st_flags == actual.st_flags,
                      posterior.st_mtimespec.tv_sec == actual.st_mtimespec.tv_sec,
                      posterior.st_mtimespec.tv_nsec == actual.st_mtimespec.tv_nsec
                else { throw Fallo.cambio }
                cambiosPropios[nodo.inodo] = posterior.st_ctimespec
            }
        }
        try retirar(raiz, en: padre, rutaActual: ruta)
    }
}
