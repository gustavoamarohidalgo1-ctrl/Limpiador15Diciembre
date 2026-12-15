import AppKit
import SwiftUI

/// «Datos del sistema»: lo que macOS guarda fuera de tu carpeta y Ajustes cuenta como «Datos del sistema», por partes,
/// con los componentes que puedes revisar y el botón de cada ajuste. Explica qué es cada elemento y solo ejecuta, tras confirmación
/// explícita, acciones fijas (como reconstruir CoreSpotlight o vaciar miniaturas sin contraseña, o las acciones fijas con
/// tu contraseña de administrador).
struct VistaSistema: View {
    @EnvironmentObject var almacen: Almacen
    @ObservedObject private var sistema = EstadoSistema.compartido
    @EstadoVista private var confirmarMiniaturas = false
    @EstadoVista private var confirmarCoreSpotlight = false
    @EstadoVista private var accionConfirmar: DatosDelSistema.AccionSistema? = nil
    @EstadoVista private var purgaConfirmar: PurgaConfirmar? = nil

    private struct PurgaConfirmar {
        let titulo: String
        let detalle: String
        let servicios: [String]
        let urgencia: Int
        let bytes: Int64
        let etiqueta: String
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                encabezado
                if let i = sistema.informe {
                    resumen(i)
                    if !i.recursos.isEmpty { seccionRecursos(i) }
                    seccionDisco(i)
                    if let cs = i.coreSpotlight { seccionCoreSpotlight(cs) }
                    seccionRoot(i)
                    if !i.restos.isEmpty { seccionRestos(i) }
                    if i.hayMiniaturas { tarjetaMiniaturas(i) }
                } else {
                    cargando
                }
            }
            .padding(28)
            .frame(maxWidth: 1100, alignment: .leading)
        }
        .defaultScrollAnchor(.top)
        .frame(minHeight: 0, maxHeight: .infinity)
        .navigationTitle("Datos del sistema")
        .task { sistema.medirSiHaceFalta(papelera: almacen.tamanoPapelera) }
        .confirmationDialog(
            accionConfirmar.map { "¿Ejecutar «\($0.titulo)»?" } ?? "",
            isPresented: Binding(get: { accionConfirmar != nil }, set: { if !$0 { accionConfirmar = nil } })
        ) {
            if let acc = accionConfirmar {
                if acc == .restaurarSleepimage {
                    Button("Restaurar con contraseña") {
                        accionConfirmar = nil
                        sistema.limpiarSistemaConContrasena([acc])
                    }
                } else {
                    Button("Ejecutar con contraseña", role: .destructive) {
                        accionConfirmar = nil
                        sistema.limpiarSistemaConContrasena([acc])
                    }
                }
            }
        } message: {
            if let acc = accionConfirmar {
                let notaExtra = acc == .desactivarSleepimage
                    ? "\n\n100 % reversible desde esta misma pantalla. Si el Mac se queda al 0 % de batería en reposo, no guardará la sesión en disco."
                    : ""
                Text("macOS te pedirá tu contraseña de administrador para ejecutar «\(acc.titulo)»:\n\n\(acc.comandoFijo)\n\nNo toca archivos personales.\(notaExtra)")
            }
        }
        .confirmationDialog(
            purgaConfirmar?.titulo ?? "",
            isPresented: Binding(get: { purgaConfirmar != nil }, set: { if !$0 { purgaConfirmar = nil } })
        ) {
            if let p = purgaConfirmar {
                Button("Purgar ahora (sin contraseña)") {
                    purgaConfirmar = nil
                    sistema.purgarCacheDelete(servicios: p.servicios, urgencia: p.urgencia, bytesObjetivo: p.bytes, etiqueta: p.etiqueta)
                }
            }
        } message: {
            if let p = purgaConfirmar {
                Text(p.detalle)
            }
        }
    }

    /// Abre un panel de Ajustes del Sistema o una app (Xcode).
    static func abrir(_ d: DatosDelSistema.Destino) {
        switch d {
        case .ajustes(let u):
            if let url = URL(string: u) { NSWorkspace.shared.open(url) }
        case .app(let id):
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }

    private var encabezado: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Datos del sistema").font(.largeTitle.weight(.bold))
                Text("Lo que Ajustes › General › Almacenamiento llama «Datos del sistema»: recursos que descarga macOS, registros, memoria virtual y lo que solo puede leer un administrador. Te explico qué es cada elemento y solo ejecuto, con tu contraseña o confirmación explícita, las acciones fijas que tú autorices.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if sistema.midiendo {
                ProgressView().controlSize(.small)
            } else {
                Button {
                    sistema.medir(papelera: almacen.tamanoPapelera)
                } label: {
                    Label("Volver a medir", systemImage: "arrow.clockwise")
                }
                .disabled(sistema.algunaAccionActiva)
                .help("Vuelve a leer los recursos, los volúmenes y los restos (solo lectura)")
            }
        }
    }

    private var cargando: some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text("Leyendo los recursos de macOS, los volúmenes y los registros…").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    // MARK: Resumen

    private func partes(_ i: DatosDelSistema.Informe) -> [(nombre: String, bytes: Int64, color: Color)] {
        [("Recursos de Apple", i.recursosTotal, Color.accentColor),
         ("Registros", i.registros?.bytes ?? 0, Color.orange),
         ("Memoria virtual", (i.sleepimage ?? 0) + i.swap, Color.purple),
         ("Solo lo ve el administrador", i.soloRoot ?? 0, Color.gray)].filter { $0.bytes > 0 }
    }

    private func resumen(_ i: DatosDelSistema.Informe) -> some View {
        let condicional = i.bytesComponentesCondicionales
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Lo que reconocí").font(.headline).foregroundStyle(.secondary)
                    Text(Formato.bytes(i.total))
                        .font(.system(size: 44, weight: .bold, design: .rounded))
                        .contentTransition(.numericText())
                    if i.soloRoot == nil {
                        Text("Sin lo que solo ve el administrador: analiza a fondo para calcularlo.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(condicional > 0 ? "Hasta \(Formato.bytes(condicional)) para revisar" : "Sin componentes para retirar")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(condicional > 0 ? .orange : .secondary)
                    Text(condicional > 0 ? "Requiere confirmación manual. El ahorro real puede ser cero." : "Los recursos detectados quedan fuera de la limpieza.")
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(.secondary)
                }
            }
            BarraPartes(partes: partes(i)).frame(height: 14)
            HStack(spacing: 16) {
                ForEach(Array(partes(i).enumerated()), id: \.offset) { _, p in
                    Label {
                        Text("\(p.nombre) · \(Formato.bytes(p.bytes))")
                    } icon: {
                        Circle().fill(p.color).frame(width: 8, height: 8)
                    }
                    .font(.caption)
                }
            }
            if i.purgable >= 100_000_000 {
                Text("macOS estima \(Formato.bytes(i.purgable)) purgables. Pueden estar incluidos en las categorías anteriores y no se suman como espacio libre.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: Recursos

    private func seccionRecursos(_ i: DatosDelSistema.Informe) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Lo que descarga macOS").font(.title2.weight(.semibold))
                Spacer()
                Text(Formato.bytes(i.recursosTotal)).foregroundStyle(.secondary)
            }
            Text("La lista muestra el tamaño instalado. Solo se proponen componentes con una opción de revisión. Confirma en su panel qué puedes quitar y vuelve a medir el espacio libre."
                 + (i.recursosIlegibles > 0 ? " Se estimaron \(Formato.bytes(i.recursosIlegibles)) por los descriptores de macOS en carpetas protegidas." : "")
                 + (i.pendientesDeRecoger > 0 ? " macOS gestiona \(Formato.bytes(i.pendientesDeRecoger)) de versiones anteriores." : ""))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            let revisables = Set(i.componentesCondicionales.map(\.id))
            ForEach(i.recursos) { r in TarjetaRecurso(recurso: r, revisable: revisables.contains(r.id)) }
        }
    }

    // MARK: Volúmenes, registros y memoria virtual

    private func seccionDisco(_ i: DatosDelSistema.Informe) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("El disco por dentro").font(.title2.weight(.semibold))
            Text("El disco de arranque tiene varios volúmenes que comparten el espacio. Ajustes cuenta unos como «macOS» y otros dentro de «Datos del sistema».")
                .font(.callout).foregroundStyle(.secondary)
            VStack(spacing: 2) {
                ForEach(Array(i.volumenes.enumerated()), id: \.element.id) { n, v in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: v.rol == "Datos" ? "internaldrive.fill" : "internaldrive").frame(width: 22).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(v.rol) · \(v.nombre)").lineLimit(1)
                            Text(v.cuentaComo + (v.nota.map { ". " + $0 } ?? "")).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Formato.bytes(v.bytes)).monospacedDigit()
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(n.isMultiple(of: 2) ? AnyShapeStyle(.background.secondary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                if let r = i.rosetta {
                    Label(r.descripcion, systemImage: "cpu")
                }
                if let r = i.registros {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Registros de macOS: \(Formato.bytes(r.bytes))\(r.masAntiguo.map { ", desde \(Formato.haceCuanto($0).lowercased())" } ?? ""). macOS los rota solo."
                              + ((r.horasPersist ?? 99) < 48 ? " Los normales solo cubren \(Int(r.horasPersist ?? 0)) horas: algo escribe muchos registros («log stats --overview» dice quién)." : "")
                              + (r.bytes > 2_000_000_000 ? " Si quieres vaciarlos, ejecuta el comando en la Terminal (pierdes el historial de diagnóstico):" : ""),
                              systemImage: "doc.text.magnifyingglass")
                        if r.bytes > 2_000_000_000 {
                            HStack(spacing: 8) {
                                Button {
                                    accionConfirmar = .registros
                                } label: {
                                    Label("Vaciar con contraseña", systemImage: "key.fill")
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                                Text("sudo log erase --all --uuidtext").font(.caption.monospaced()).textSelection(.enabled)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                                Button("Copiar") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString("sudo log erase --all --uuidtext", forType: .string)
                                }
                                .controlSize(.small)
                            }
                            .padding(.leading, 24)
                        }
                    }
                } else if !i.registrosMedibles {
                    Label("Registros de macOS: no los puedo medir (hace falta ser administrador).", systemImage: "doc.text.magnifyingglass")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Label("Memoria virtual: imagen de hibernación \(i.sleepimage.map(Formato.bytes) ?? "no hay")"
                          + (i.sleepimage != nil ? " (la usa el Mac para dormir sin perder lo abierto si se agota la batería; macOS la vuelve a crear)" : "")
                          + " · memoria de intercambio \(Formato.bytes(i.swap))"
                          + (i.swap > 1_000_000_000 ? ". Puede reducirse temporalmente al reiniciar." : "."),
                          systemImage: "memorychip")
                    if let sleep = i.sleepimage, sleep > 0 {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Button {
                                    accionConfirmar = .desactivarSleepimage
                                } label: {
                                    Label("Desactivar sleepimage (reversible, \(Formato.bytes(sleep)))", systemImage: "moon.zzz")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.purple)
                                .controlSize(.small)
                                .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                                if i.hibernacion == 0 {
                                    Button {
                                        accionConfirmar = .restaurarSleepimage
                                    } label: {
                                        Label("Restaurar hibernación", systemImage: "arrow.uturn.backward")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                                }
                            }
                            Text("100 % reversible. Si el Mac llega al 0 % de batería estando en reposo, no guardará la sesión en disco.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 24)
                    } else if i.hibernacion == 0 {
                        HStack(spacing: 8) {
                            Button {
                                accionConfirmar = .restaurarSleepimage
                            } label: {
                                Label("Restaurar hibernación", systemImage: "arrow.uturn.backward")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                            Text("Hibernación a disco desactivada (hibernatemode 0). Puedes restaurar los valores de fábrica de macOS.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 24)
                    }
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: CoreSpotlight

    private func seccionCoreSpotlight(_ cs: CoreSpotlightDiagnostico.Estado) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Label("Índice de CoreSpotlight", systemImage: "magnifyingglass.circle.fill")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(cs.inflado ? Color.orange : Color.primary)
                if cs.inflado {
                    Text("Inflado")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                }
                Spacer()
                Text(Formato.bytes(cs.bytesFisicos))
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
            }
            Text(cs.resumen)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                if cs.bytesPipeline > 50_000_000 {
                    Label("Cola de indexación (PipelineStorage): \(Formato.bytes(cs.bytesPipeline))",
                          systemImage: "tray.full")
                }
                if let docIDs = cs.docIDs, let vivos = cs.objetosVivos {
                    let ratioTexto = cs.ratioInflado.map { String(format: " (ratio %.1f×)", $0) } ?? ""
                    Label("Entradas del índice: \(Formato.numero(docIDs)) docIDs frente a \(Formato.numero(vivos)) objetos vivos\(ratioTexto)",
                          systemImage: "chart.bar.doc.horizontal")
                } else if let docIDs = cs.docIDs {
                    Label("Entradas del índice: \(Formato.numero(docIDs)) docIDs",
                          systemImage: "chart.bar.doc.horizontal")
                } else if let vivos = cs.objetosVivos {
                    Label("Objetos vivos indexados: \(Formato.numero(vivos))",
                          systemImage: "chart.bar.doc.horizontal")
                }
                if cs.inflado && cs.ahorroEstimado > 0 {
                    Label("Ahorro estimado al reconstruir: ~\(Formato.bytes(cs.ahorroEstimado))",
                          systemImage: "arrow.down.circle")
                        .foregroundStyle(.orange)
                }
                if !cs.pipelinesAtascados.isEmpty {
                    Label("Pipelines atascados (\(cs.pipelinesAtascados.count)): \(Formato.listaCorta(cs.pipelinesAtascados, maximo: 5))",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            if let m = sistema.mensajeCoreSpotlight {
                Label(m, systemImage: sistema.ultimoExitoCoreSpotlight ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(sistema.ultimoExitoCoreSpotlight ? .green : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                if cs.inflado {
                    Button {
                        confirmarCoreSpotlight = true
                    } label: {
                        Label(sistema.reconstruyendoCoreSpotlight
                              ? "Reconstruyendo índice…"
                              : "Reconstruir índice de CoreSpotlight",
                              systemImage: "arrow.clockwise.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                } else {
                    Button {
                        confirmarCoreSpotlight = true
                    } label: {
                        Label(sistema.reconstruyendoCoreSpotlight
                              ? "Reconstruyendo índice…"
                              : "Reconstruir índice de CoreSpotlight",
                              systemImage: "arrow.clockwise.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                }
                if sistema.reconstruyendoCoreSpotlight {
                    ProgressView().controlSize(.small)
                }
                Text("Sin contraseña · Solo reconstruye el índice derivado en tu carpeta de usuario; no borra correos, notas ni mensajes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .confirmationDialog("¿Reconstruir el índice de CoreSpotlight?", isPresented: $confirmarCoreSpotlight) {
                Button("Reconstruir índice") {
                    sistema.reconstruirCoreSpotlight()
                }
            } message: {
                Text("Elimina únicamente el índice derivado de búsquedas de CoreSpotlight en tu carpeta de usuario (sin contraseña). macOS lo vuelve a indexar en segundo plano. No borra tus correos, notas, mensajes ni archivos personales.")
            }
        }
        .padding(18)
        .background(cs.inflado ? AnyShapeStyle(Color.orange.opacity(0.08)) : AnyShapeStyle(.background.secondary),
                    in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: Lo que solo ve root

    private func seccionRoot(_ i: DatosDelSistema.Informe) -> some View {
        let spotlightProactivo = (i.purgableDetalle?.spotlightUrgencia4 ?? 0) >= 2_000_000_000
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Lo que solo ve el administrador").font(.title2.weight(.semibold))
                Spacer()
                if let s = i.soloRoot { Text("unos \(Formato.bytes(s))").font(.title3.weight(.semibold)).monospacedDigit() }
            }
            Text(textoRoot(i))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let pd = i.purgableDetalle {
                desglosePurgableView(pd, informe: i)
                if spotlightProactivo {
                    alertaSpotlightV100(
                        texto: "El índice del sistema (.Spotlight-V100) retiene \(Formato.bytes(pd.spotlightUrgencia4)) en caché purgable de Spotlight (Urgency 4). Puedes reconstruirlo ahora con tu contraseña sin esperar a que macOS lo purgue (las búsquedas salen incompletas durante horas):"
                    )
                }
            }
            if i.restos.isEmpty, let m = sistema.mensajeLimpiezaSistema {
                Label(m, systemImage: sistema.ultimoExitoLimpiezaSistema ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(sistema.ultimoExitoLimpiezaSistema ? .teal : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let c = i.cuentasBorradas {
                Label("Las cuentas que se borraron guardando su carpeta en una imagen (/Users/Deleted Users) ocupan \(Formato.bytes(c)). No son de macOS y no cuentan aquí: si ya no las necesitas, puedes borrarlas tú desde el Finder (te pedirá tu contraseña).",
                      systemImage: "person.crop.circle.badge.xmark")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !i.ocultos.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(i.ocultos) { o in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: o.protegida ? "lock.shield" : "key").frame(width: 20).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(o.que).font(.callout)
                                Text(o.ruta).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Text(o.protegida ? "protegido por macOS" : "se mide con contraseña").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            HStack(spacing: 12) {
                Button {
                    sistema.medirConContrasena()
                } label: {
                    Label("Medir con contraseña", systemImage: "key.fill")
                }
                .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                .help("Ejecuta «du» como administrador para ver cuánto ocupa cada carpeta. Solo lee.")
                if sistema.midiendoRoot { ProgressView().controlSize(.small) }
                Text("Solo lee: ejecuta «du» como administrador con un comando fijo (también mide las carpetas de las otras cuentas, solo su tamaño), y macOS te pide la contraseña en su propia ventana. Lo protegido por macOS no se puede medir ni así.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let m = sistema.mensajeRoot { Text(m).font(.callout.weight(.medium)) }
            if let lista = sistema.medidaRoot, !lista.isEmpty {
                VStack(spacing: 2) {
                    ForEach(Array(lista.prefix(15).enumerated()), id: \.element.id) { n, m in
                        HStack {
                            Text(m.ruta).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(Formato.bytes(m.bytes)).monospacedDigit()
                        }
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(n.isMultiple(of: 2) ? AnyShapeStyle(.background) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                if !spotlightProactivo,
                   let s = lista.first(where: { $0.ruta.hasSuffix("/.Spotlight-V100") }),
                   almacen.disco.total > 0, s.bytes * 20 > almacen.disco.total {
                    alertaSpotlightV100(
                        texto: "El índice de Spotlight (.Spotlight-V100, \(Formato.bytes(s.bytes))) pasa del 5 % del disco. Si crees que está dañado, puedes rehacerlo con tu contraseña (las búsquedas salen incompletas durante horas):"
                    )
                }
            }
        }
        .padding(18)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16))
    }

    private func desglosePurgableView(_ pd: DatosDelSistema.DesglosePurgable, informe i: DatosDelSistema.Informe) -> some View {
        let puedeSolicitarMobileAsset = !i.tieneXcodeInstalado && pd.mobileAssetUrgencia4 >= 500_000_000
        let bytesCachesU3 = pd.fspurgeable + pd.appContainers
        let puedePurgarCachesU3 = bytesCachesU3 >= 500_000_000
        return VStack(alignment: .leading, spacing: 8) {
            Label("Desglose de espacio purgable (CacheDelete)", systemImage: "chart.pie")
                .font(.callout.weight(.semibold))
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Estimación con presión normal (Urgency 3)")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text(Formato.bytes(pd.urgencia3Total))
                        .font(.callout.weight(.semibold).monospacedDigit())
                }
                Text("Spotlight: \(Formato.bytes(pd.spotlightUrgencia3)) · Cachés/ANE: \(Formato.bytes(pd.fspurgeable))"
                     + (pd.appContainers > 0 ? " · Contenedores: \(Formato.bytes(pd.appContainers))" : ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Purgable bajo presión extrema (Urgency 4)")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text(Formato.bytes(pd.urgencia4Total))
                        .font(.callout.weight(.semibold).monospacedDigit())
                }
                Text("Incluye Spotlight: \(Formato.bytes(pd.spotlightUrgencia4)) · MobileAsset: \(Formato.bytes(pd.mobileAssetUrgencia4))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Ambas estimaciones pueden incluir los mismos archivos. macOS elige qué purgar y puede no liberar espacio.")
                    .font(.caption).foregroundStyle(.secondary)
                if let m = sistema.mensajeCacheDelete {
                    Label(m, systemImage: sistema.ultimoExitoCacheDelete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(sistema.ultimoExitoCacheDelete ? .teal : .orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if puedeSolicitarMobileAsset || puedePurgarCachesU3 || sistema.purgandoCacheDelete {
                    HStack(spacing: 8) {
                        if puedeSolicitarMobileAsset {
                            Button {
                                purgaConfirmar = PurgaConfirmar(
                                    titulo: "¿Solicitar una purga de MobileAsset (U4)?",
                                    detalle: "macOS estima hasta \(Formato.bytes(pd.mobileAssetUrgencia4)) purgables. La solicitud abarca todo el servicio MobileAsset. La app no puede elegir componentes concretos ni garantizar el resultado. Algunos recursos podrían volver a descargarse.",
                                    servicios: ["com.apple.mobileassetd.cache-delete"],
                                    urgencia: 4,
                                    bytes: pd.mobileAssetUrgencia4,
                                    etiqueta: "MobileAsset U4"
                                )
                            } label: {
                                Label("Solicitar purga de MobileAsset U4", systemImage: "shippingbox")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.teal)
                            .controlSize(.small)
                            .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                        }
                        if puedePurgarCachesU3 {
                            Button {
                                var servs = ["com.apple.fspurgeable_data"]
                                if pd.appContainers > 0 { servs.append("com.apple.cache_delete_app_container_caches") }
                                purgaConfirmar = PurgaConfirmar(
                                    titulo: "¿Purgar cachés del sistema (U3)?",
                                    detalle: "Solicita a macOS (CacheDelete Urgency 3, sin contraseña) liberar hasta \(Formato.bytes(bytesCachesU3)) en cachés purgables del sistema y contenedores. No toca tus archivos.",
                                    servicios: servs,
                                    urgencia: 3,
                                    bytes: bytesCachesU3,
                                    etiqueta: "Cachés del sistema U3"
                                )
                            } label: {
                                Label("Purgar cachés U3 (\(Formato.bytes(bytesCachesU3)))", systemImage: "sparkles")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                        }
                        if sistema.purgandoCacheDelete {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
    }

    private func alertaSpotlightV100(texto: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(texto, systemImage: "magnifyingglass")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button {
                    accionConfirmar = .reconstruirSpotlight
                } label: {
                    Label("Reconstruir con contraseña", systemImage: "key.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                Text("sudo mdutil -E /").font(.caption.monospaced()).textSelection(.enabled)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                Button("Copiar") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("sudo mdutil -E /", forType: .string)
                }
                .controlSize(.small)
            }
            .padding(.leading, 24)
        }
        .padding(10)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    /// Qué es lo que solo ve el administrador o, si no se sabe, por qué.
    private func textoRoot(_ i: DatosDelSistema.Informe) -> String {
        guard i.soloRoot != nil else {
            return !i.accesoTotal
                ? "Sin «Acceso total al disco» no puedo separar lo que solo ve el administrador de tus datos protegidos (Fotos, Mail, los contenedores de las apps). Dale el permiso y analiza otra vez."
                : "Analiza a fondo para calcularlo: es lo que ocupa el volumen de datos menos todo lo que puedo medir, y hace falta un análisis reciente (después de limpiar, o si pasó un rato, analiza otra vez)."
        }
        var t = "Lo que ocupa el volumen de datos menos lo que pude medir (tu carpeta, las apps, /Library, /private…) y lo que macOS no deja leer pero cuyo tamaño dicen sus descriptores. Suele ser el índice de Spotlight, el historial de cambios de archivos, las versiones de tus documentos y las bases de datos de los servicios de macOS, y también lo que no recorro de tu Biblioteca (Mail, Mensajes…)."
        if !i.otrasCuentas.isEmpty {
            t += " Incluye además las carpetas de otras cuentas de este Mac (\(Formato.listaCorta(i.otrasCuentas, maximo: 4))), que no puedo leer: son de esas cuentas, no de macOS."
        }
        if almacen.instantaneas > 0 {
            t += " Cuenta también lo que retienen \(almacen.instantaneas == 1 ? "1 instantánea local" : "\(almacen.instantaneas) instantáneas locales") del disco"
                + (almacen.instantaneasTM > 0 ? ": las de Time Machine se pueden adelgazar desde el Resumen." : ".")
        }
        return t + " Lo protegido por macOS no se borra a mano; aquí te explico qué es cada elemento y solo ejecuto, con tu contraseña, las acciones fijas que tú confirmes explícitamente."
    }

    // MARK: Restos y miniaturas

    private func seccionRestos(_ i: DatosDelSistema.Informe) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Restos fuera de tu carpeta").font(.title2.weight(.semibold))
                Spacer()
                if sistema.limpiandoSistema { ProgressView().controlSize(.small) }
            }
            Text("Son de root: los que tienen acción segura fija puedes limpiarlos desde aquí con el diálogo de contraseña de macOS; el resto queda para copiar en la Terminal o quitar desde Ajustes.")
                .font(.callout).foregroundStyle(.secondary)
            if let m = sistema.mensajeLimpiezaSistema {
                Label(m, systemImage: sistema.ultimoExitoLimpiezaSistema ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(sistema.ultimoExitoLimpiezaSistema ? .teal : .orange)
            }
            ForEach(i.restos) { r in
                TarjetaResto(resto: r, limpiando: sistema.algunaAccionActiva || almacen.ocupado) { acc in
                    accionConfirmar = acc
                }
            }
        }
    }

    private func tarjetaMiniaturas(_ i: DatosDelSistema.Informe) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled").font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Miniaturas del Finder\(i.miniaturas.map { ": \(Formato.bytes($0))" } ?? "")").font(.headline)
                Text("Las vistas previas que el Finder y Quick Look hacen de tus archivos. macOS no deja leerlas, pero sí vaciarlas sin contraseña («qlmanage -r cache»). Se rehacen solas al abrir las carpetas.")
                    .font(.callout).foregroundStyle(.secondary)
                if let m = sistema.mensajeMiniaturas { Text(m).font(.callout.weight(.medium)) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if sistema.vaciandoMiniaturas { ProgressView().controlSize(.small) }
            Button("Vaciar las miniaturas") { confirmarMiniaturas = true }
                .disabled(sistema.algunaAccionActiva || almacen.ocupado)
                .confirmationDialog("¿Vaciar las miniaturas del Finder?", isPresented: $confirmarMiniaturas) {
                    Button("Vaciar las miniaturas", role: .destructive) { sistema.vaciarMiniaturas() }
                } message: {
                    Text("macOS borra su caché de miniaturas y las vuelve a hacer cuando abras las carpetas (al principio, con algo de trabajo en las que tienen muchas fotos o PDF). No se toca ningún archivo tuyo.")
                }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Diferencia el tamaño de la instalación del subconjunto que se puede revisar.
struct TarjetaRecurso: View {
    let recurso: DatosDelSistema.Recurso
    let revisable: Bool
    @EstadoVista private var abierto = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: recurso.icono).font(.title3).foregroundStyle(.tint).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(recurso.titulo).font(.headline)
                    Text(recurso.que).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(Formato.bytes(recurso.bytes)).font(.title3.weight(.bold).monospacedDigit())
                    if revisable {
                        Text("Hasta \(Formato.bytes(recurso.bytesCondicionales)) por confirmar").font(.caption).foregroundStyle(.orange)
                    } else {
                        Text("Solo informativo").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(recurso.estado, id: \.self) { e in
                Label(e, systemImage: "info.circle").font(.callout)
            }
            if let a = recurso.ajuste, revisable {
                HStack(alignment: .top) {
                    Label(a, systemImage: "gearshape").font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if let d = recurso.destino, let b = recurso.boton {
                        Button(b) { VistaSistema.abrir(d) }
                    }
                }
                if let c = recurso.consecuencia {
                    Text(c).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !recurso.detalles.isEmpty {
                DisclosureGroup(isExpanded: $abierto) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(recurso.detalles, id: \.self) { Text($0).font(.caption) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("Detalles · medido \(recurso.medida)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Un resto de root: qué es, acción fija ejecutable con contraseña (si aplica), comando copiable o ajuste que lo quita.
struct TarjetaResto: View {
    let resto: DatosDelSistema.Resto
    var limpiando: Bool = false
    var ejecutar: ((DatosDelSistema.AccionSistema) -> Void)? = nil
    @EstadoVista private var copiado = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: resto.enMarcha ? "bolt.fill" : (resto.accion != nil ? "key.fill" : "terminal"))
                    .foregroundStyle(resto.enMarcha ? Color.orange : (resto.accion != nil ? Color.teal : Color.secondary)).frame(width: 20)
                Text(resto.titulo).font(.headline).lineLimit(2)
                Spacer()
                Text(resto.bytes.map(Formato.bytes) ?? "sin medir").monospacedDigit().foregroundStyle(.secondary)
            }
            Text(resto.detalle).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let acc = resto.accion, let ejecutar {
                HStack(spacing: 8) {
                    Button {
                        ejecutar(acc)
                    } label: {
                        Label("Limpiar con contraseña", systemImage: "key.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)
                    .controlSize(.small)
                    .disabled(limpiando)
                    if let c = resto.comando {
                        Button(copiado ? "Copiado" : "Copiar comando") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(c, forType: .string)
                            copiado = true
                        }
                        .controlSize(.small)
                    }
                }
            } else if let c = resto.comando {
                HStack(alignment: .top) {
                    Text(c).font(.caption.monospaced()).textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    Button(copiado ? "Copiado" : "Copiar") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(c, forType: .string)
                        copiado = true
                    }
                    .help("Copia los comandos para pegarlos en la Terminal")
                }
            }
            if let d = resto.destino {
                Button("Abrir Ajustes") { VistaSistema.abrir(d) }
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Una barra con las partes de «Datos del sistema», cada una de su color y de su tamaño.
struct BarraPartes: View {
    let partes: [(nombre: String, bytes: Int64, color: Color)]

    var body: some View {
        GeometryReader { g in
            let total = max(1, partes.reduce(Int64(0)) { $0 + $1.bytes })
            let ancho = max(0, g.size.width - CGFloat(max(0, partes.count - 1) * 2))
            HStack(spacing: 2) {
                ForEach(Array(partes.enumerated()), id: \.offset) { _, p in
                    Rectangle().fill(p.color.gradient)
                        .frame(width: max(2, ancho * CGFloat(Double(p.bytes) / Double(total))))
                }
            }
            .clipShape(Capsule())
        }
    }
}
