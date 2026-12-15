import Foundation

/// Solo lectura. La ventana de autenticación pertenece a macOS. El comando
/// es fijo y no recibe nombres del inventario ni argumentos del usuario.
struct MedicionAdicional: Sendable {
    typealias Accion = DatosDelSistema.AccionSistema
    static let simbolos = "/System/Library/Caches/com.apple.coresymbolicationd/data"
    static let cola = "/private/var/dirs_cleaner"
    static let fechaLimite: TimeInterval = 300
    let fecha: Date
    private let medidos: [Accion: Int64]

    init(salida: String, fecha: Date = Date()) {
        self.fecha = fecha
        var tamano = [Accion: Int64]()
        for linea in salida.split(whereSeparator: \.isNewline) {
            let partes = linea.split(separator: "\t")
            guard partes.count == 2, let kb = Int64(partes[0].trimmingCharacters(in: .whitespaces)),
                  kb >= 0, kb <= Int64.max / 1024 else { continue }
            let accion: Accion
            if partes[1] == Self.simbolos { accion = .simbolosSistema }
            else if partes[1] == Self.cola { accion = .colaDeBorrado }
            else { continue }
            tamano[accion] = min(tamano[accion] ?? Int64.max, kb * 1024)
        }
        medidos = tamano
    }

    func bytes(_ accion: Accion, ahora: Date = Date()) -> Int64 {
        guard (0...Self.fechaLimite).contains(ahora.timeIntervalSince(fecha)), let b = medidos[accion],
              accion != .simbolosSistema || b > 500_000_000 else { return 0 }
        return b
    }

    static func leer() -> Self? {
        let comando = """
        do shell script "for d in /System/Library/Caches/com.apple.coresymbolicationd/data /private/var/dirs_cleaner; do if test -e $d && test ! -L $d; then /usr/bin/du -skx $d 2>/dev/null; fi; done; exit 0" with prompt "LimpiadorMac quiere medir las cachés de símbolos y temporales pendientes. Esta consulta no borra nada." with administrator privileges without altering line endings
        """
        let r = Shell.ejecutar("/usr/bin/osascript", ["-e", comando], limite: 120)
        return r.estado == 0 ? Self(salida: r.salida) : nil
    }
}
