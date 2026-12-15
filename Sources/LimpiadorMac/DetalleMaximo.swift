import SwiftUI

/// Desglose informativo del mismo lote que ejecuta Máximo. Ninguna etiqueta
/// autoriza una acción. Un elemento solo puede contribuir a una fila.
enum AreaMaximo: String, CaseIterable {
    case codex = "Compresión del entorno de Codex"
    case firmas = "Copias de firma de Brave"
    case caches = "Cachés de Brave, Codex y OpenCode"
    case pruebas = "Pruebas temporales de OpenBot"
    case electron = "Caché de Electron de OpenBot"
    case antigravity = "Antigravity · Instaladores, cachés y compresión"
    case modulos = "Cachés de Clang, Swift, npm y tsx"
    case programas = "Compresión de programas compilados"
    case siga = "Entornos temporales de SIGA"
    case cargo = "Paquetes duplicados de Rust"
    case tectonic = "Caché de Tectonic"
    case node = "Dependencias de Bun y OpenBot"

    static func identificar(_ el: Elemento) -> Self? {
        if CacheBun.reconoce(el) { return .node }
        if el.nombre == CachesMaximo200.instaladores || el.dueno == "Antigravity" { return .antigravity }
        if el.nombre == CachesMaximo200.metal { return .caches }
        if ModulosClang.esGrupo(el) || el.nombre == CachesMaximo200.tsx ||
            (el.accion == .borrar && el.dueno == "npm") { return .modulos }
        if PruebasOpenBot.esGrupo(el) { return .pruebas }
        if el.dueno == "SIGA" && OptimizacionSIGA.esGrupo(el) { return .siga }
        if el.nombre == CargoVerificado.nombre { return .cargo }
        if case .comprimir(let c) = el.accion {
            if c.bun != nil { return .node }
            if c.raices.contains(where: { $0.hasSuffix("/.openbot-build") || $0.contains("/.openbot-build/") }) { return .pruebas }
            if let programa = c.programaMaximo { return programa.esElectron ? .electron : .programas }
            if c.raices.contains(where: { $0.contains("/.cache/codex-runtimes/codex-primary-runtime/") }) { return .codex }
            if c.raices.contains(where: { $0.contains("/Library/Caches/TectonicProject.Tectonic/") }) { return .tectonic }
        }
        guard el.accion == .borrar, let primera = el.rutas.first else { return nil }
        switch el.categoria {
        case .sistema:
            let nombre = primera.lastPathComponent.lowercased()
            if nombre.hasPrefix("com.brave.browser."), nombre.hasSuffix(".code_sign_clone") { return .firmas }
            if primera.deletingLastPathComponent().lastPathComponent == "com.brave.Browser.code_sign_clone",
               nombre.hasPrefix("code_sign_clone.") { return .firmas }
            if el.riesgo == .seguro && (nombre == "com.brave.browser.helper" || nombre == "com.openai.codex.helper") { return .caches }
        case .cachesApps:
            if el.nombre == ArchivosMaximo.nombreCache { return .caches }
            if CacheElectronAPFS.esCache(el), primera.path.contains("/OpenBot/electron-dist/") { return .electron }
            if el.riesgo == .seguro && el.rutas.contains(where: {
                let ruta = $0.path
                return ruta.contains("/Library/Caches/BraveSoftware") || ruta.contains("/Library/Caches/Codex")
                    || ruta.contains("/Library/Application Support/BraveSoftware/Brave-Browser")
                    || ruta.contains("/Library/Application Support/Codex/")
            }) { return .caches }
        case .desarrollo:
            if primera.path == Rutas.enHome(".bun/install/cache").path { return .node }
        case .proyectos:
            let padre = primera.deletingLastPathComponent()
            if padre.lastPathComponent == "node_modules", padre.path.lowercased().contains("/openbot"),
               ![".cache", ".vite"].contains(primera.lastPathComponent) { return .node }
        default: break
        }
        return nil
    }

    struct Fila {
        let area: AreaMaximo
        let bytes: Int64
        let estado: String
        var texto: String {
            guard bytes > 0 else { return estado }
            return estado.isEmpty ? Formato.bytes(bytes) : "\(Formato.bytes(bytes)) · \(estado)"
        }
    }

    static func filas(lote: LoteMaximo, visibles: [Elemento]) -> [Fila] {
        let grupos = Dictionary(grouping: visibles, by: identificar)
        let alCerrar = Set(lote.apps.flatMap(\.elementos) + lote.sesion.proyectos.flatMap(\.elementos))
        var medidas = [UUID: Int64]()
        _ = Totales.sumaSinRepetir(lote.inmediatos, aPapelera: lote.aPapelera) { id, bytes in
            medidas[id, default: 0] += bytes
        }
        return allCases.map { area in
            let elementos = grupos[area] ?? []
            let bytes = elementos.reduce(Int64(0)) { $0 + (medidas[$1.id] ?? 0) }
            let estado: String
            if bytes > 0 {
                estado = elementos.contains { (medidas[$0.id] ?? 0) > 0 && alCerrar.contains($0.id) }
                    ? "con cierre" : ""
            } else if elementos.isEmpty {
                estado = "Sin candidatos aptos"
            } else if elementos.contains(where: { $0.abiertoAhora }) {
                let enUso = elementos.filter { $0.abiertoAhora && $0.riesgo == .seguro && !$0.desmarcadoAMano }
                let espera = Totales.sumaSinRepetir(enUso)
                estado = espera > 0 ? "En uso · \(Formato.bytes(espera)) fuera" : "En uso"
            } else if elementos.contains(where: { $0.esperaQuieto }) {
                estado = "En espera · 30 min sin cambios"
            } else if area == .node && elementos.contains(where: {
                $0.cambioAnalizado.map { Date().timeIntervalSince($0) < Escaner.esperaProyecto } ?? false
            }) {
                estado = "En espera · 2 h sin cambios"
            } else if elementos.contains(where: { $0.desmarcadoAMano }) {
                estado = "Desmarcado"
            } else if elementos.contains(where: { $0.soloEnConjuntoAPFS && medidas[$0.id] != nil }) {
                estado = "Conjunto APFS"
            } else {
                estado = "Fuera del ahorro"
            }
            return Fila(area: area, bytes: bytes, estado: estado)
        }
    }
}

struct DetalleMaximo: View {
    let lote: LoteMaximo
    let visibles: [Elemento]
    @EstadoVista private var expandido = false

    var body: some View {
        DisclosureGroup(isExpanded: $expandido) {
            if expandido {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(AreaMaximo.filas(lote: lote, visibles: visibles), id: \.area) { fila in
                        HStack {
                            Text(fila.area.rawValue)
                            Spacer()
                            Text(fila.texto).monospacedDigit()
                                .foregroundStyle(fila.bytes > 0 ? Color.primary : Color.secondary)
                        }
                    }
                    Divider()
                    Text("Estas cifras ya forman parte del ahorro estimado. El espacio compartido de APFS se calcula aparte para todo el lote. Solo se limpian las pruebas inactivas. Los paquetes de OpenBot se tendrán que reinstalar si se eliminan.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(.top, 6)
            }
        } label: {
            Label("Ahorro por área de optimización (\(AreaMaximo.allCases.count))", systemImage: "list.bullet")
                .fontWeight(.semibold)
        }
        .font(.callout)
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }
}
