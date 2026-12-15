import AppKit
import SwiftUI

/// La hoja mantiene las decisiones sobre datos locales solo hasta que se cierra.
struct OpcionesDesarrolloMaximo: View {
    let lote: LoteMaximo
    let visibles: [Elemento]
    let resultados: [Elemento]
    let notas: [NotaGrande]
    let comprimir: Bool
    let archivoSIGA: ArchivoSIGA.Plan?
    let copiasSIGA: [ArchivoSIGA.Copia]
    @Binding var archivarSIGA: Bool
    @Binding var conservarInstalaciones: Bool
    @Binding var conservarBun: Bool
    @Binding var seleccion: Set<UUID>

    var body: some View {
        let bases = notas.filter { $0.titulo == ArchivosMaximo.tituloPostgres }.sorted { $0.bytes > $1.bytes }
        let bun = visibles.first { $0.planBun != nil }
        let hayPruebas = visibles.contains(where: PruebasOpenBot.esGrupo)
            || notas.contains { $0.titulo == PruebasOpenBot.tituloEspera }
        let caches = lote.inmediatos.filter { CacheBun.reconoce($0) }
        VStack(alignment: .leading, spacing: 9) {
                Label("Proyectos y pruebas", systemImage: "hammer").font(.callout.weight(.semibold))
                Toggle("Conservar las dependencias instaladas en node_modules", isOn: $conservarInstalaciones)
                    .toggleStyle(.checkbox)
                if !caches.isEmpty {
                    Text("Cachés de instalación de Bun · \(Formato.bytes(Totales.sumaSinRepetir(caches))) previstos. La próxima instalación podrá descargar paquetes.")
                    DisclosureGroup("Ver las cachés de Bun seleccionadas") {
                        ForEach(caches) { el in
                            Text(Formato.rutaCorta(el.rutaPrincipal.path))
                                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        }
                    }
                } else if conservarInstalaciones {
                    Text("Las cachés de Bun se revisan por separado. Los paquetes en uso o necesarios para otras carpetas se conservan.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Si se eliminan paquetes, tendrás que instalarlos de nuevo para ejecutar los proyectos.").foregroundStyle(.orange)
                }
                if let bun {
                    Toggle("Conservar también las cachés que se pueden comprimir junto con los paquetes", isOn: $conservarBun)
                        .toggleStyle(.checkbox)
                    if lote.inmediatos.contains(where: { $0.id == bun.id }) {
                        Text("Se optimizarán los paquetes instalados. Ahorro estimado de \(Formato.bytes(bun.bytesLiberables)).")
                        Text(bun.detalle)
                    } else if conservarBun {
                        Text(comprimir ? "Las dependencias se conservan. El grupo de compresión está en espera."
                                       : "Las dependencias se conservan. Activa la compresión para optimizarlas.")
                    } else if !conservarInstalaciones {
                        Text("Máximo compara la compresión con la retirada de dependencias disponibles. Si se retiran, tendrás que volver a instalarlas.")
                    }
                }
                if let archivoSIGA {
                    Divider()
                    Toggle("Archivar y verificar \(archivoSIGA.raices.count) carpetas temporales de SIGA en Descargas", isOn: $archivarSIGA)
                        .toggleStyle(.checkbox)
                    Text("\(Formato.numero(archivoSIGA.archivos)) archivos · \(archivoSIGA.bases) bases PostgreSQL · \(Formato.bytes(archivoSIGA.bytes)) antes de comprimir")
                        .foregroundStyle(.secondary)
                    Text("Se restaurará una copia de prueba y se verificará antes de sustituir los originales por el archivo .\(archivoSIGA.formato) y su guía. Tendrás que restaurarlos para usarlos. El ahorro se mide al terminar.")
                    DisclosureGroup("Ver carpetas de SIGA") {
                        ForEach(archivoSIGA.raices, id: \.self) { ruta in
                            Text(ruta).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        }
                    }
                } else {
                    Label("SIGA · Sin carpetas temporales aptas para archivar en este análisis.", systemImage: "archivebox")
                        .foregroundStyle(.secondary)
                }
                ForEach(copiasSIGA, id: \.archivo) { copia in
                    HStack {
                        Text(copia.archivo.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Ver archivo y guía en Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([copia.archivo, copia.guia])
                        }.controlSize(.small)
                    }
                }
                if !resultados.isEmpty {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Marca solo los resultados que quieras enviar a la Papelera. Seguirán ocupando espacio hasta vaciarla.")
                            ForEach(resultados) { el in
                                HStack(alignment: .firstTextBaseline) {
                                    Toggle(isOn: Binding(get: { seleccion.contains(el.id) }, set: { elegido in
                                        if elegido { seleccion.insert(el.id) } else { seleccion.remove(el.id) }
                                    })) {
                                        Text("\(el.nombre) · \(Formato.bytes(el.tamano))").fontWeight(.medium)
                                    }
                                    .toggleStyle(.checkbox)
                                    Spacer()
                                    Button("Ver en Finder") { NSWorkspace.shared.activateFileViewerSelecting(el.rutas) }
                                        .controlSize(.small)
                                }
                                Text(Formato.rutaCorta(el.rutaPrincipal.path)).lineLimit(1).truncationMode(.middle)
                                    .help(el.detalle)
                            }
                        }.padding(.top, 5)
                    } label: {
                        let elegidos = resultados.filter { seleccion.contains($0.id) }
                        Text("Resultados a la Papelera · \(elegidos.count) de \(resultados.count)")
                    }
                }
                if !bases.isEmpty {
                    DisclosureGroup("PostgreSQL de SIGA · \(Formato.bytes(bases.reduce(Int64(0)) { $0 + $1.bytes })) en disco") {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Las bases quedan fuera del borrado directo. Solo se archivan las que pertenecen a las carpetas elegidas arriba y se verifican apagadas.")
                            if !ArchivoSIGA.postgresDisponible {
                                Text("Las sesiones con bases requieren pg_controldata de PostgreSQL 16.").foregroundStyle(.orange)
                            }
                            ForEach(bases, id: \.ruta) { nota in
                                HStack {
                                    Text(Formato.rutaCorta(nota.ruta)).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(Formato.bytes(nota.bytes)).monospacedDigit()
                                    Button("Ver") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: nota.ruta)]) }
                                        .controlSize(.small)
                                }
                            }
                        }.padding(.top, 5)
                    }
                }
                if hayPruebas {
                    DisclosureGroup("Evitar que Bun repita la caché en cada prueba") {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Para compartir la caché entre sesiones, define esta variable en la terminal que lanza las pruebas antes de ejecutarlas.")
                            Text(#"export BUN_RUNTIME_TRANSPILER_CACHE_PATH="$HOME/Library/Caches/bun/@t@""#)
                                .font(.caption.monospaced()).textSelection(.enabled)
                        }.padding(.top, 5)
                    }
                }
            }
            .font(.caption).fixedSize(horizontal: false, vertical: true)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }
}
