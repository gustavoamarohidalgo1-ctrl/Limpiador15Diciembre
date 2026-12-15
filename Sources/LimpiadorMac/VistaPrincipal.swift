import AppKit
import SwiftUI

struct VistaPrincipal: View {
    @EnvironmentObject var almacen: Almacen
    @EstadoVista private var mostrarConfirmacion = false
    @EstadoVista private var mostrarMaximo = false
    /// Resultado mostrado en `HojaResultado`: se abre justo después de cerrar `HojaConfirmacion`/`HojaMaximo`
    /// para evitar colisiones de dos `.sheet` simultáneas en macOS 27 (AttributeGraph).
    @EstadoVista private var resultadoMostrado: ResultadoLimpieza?

    var body: some View {
        NavigationSplitView {
            BarraLateral()
                .navigationSplitViewColumnWidth(min: 260, ideal: 280, max: 340)
        } detail: {
            Group {
                switch almacen.seccion ?? .resumen {
                case .resumen: VistaResumen()
                case .explorador: VistaExplorador()
                case .sistema: VistaSistema()
                case .categoria(let c): VistaCategoria(categoria: c).id(c)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom) {
                if almacen.seccion != .explorador && almacen.seccion != .sistema && almacen.analizado {
                    BarraLimpiar(mostrarConfirmacion: $mostrarConfirmacion, mostrarMaximo: $mostrarMaximo)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    almacen.analizar()
                } label: {
                    Label(almacen.analizado ? "Volver a analizar" : "Analizar a fondo",
                          systemImage: almacen.analizado ? "arrow.clockwise" : "sparkle.magnifyingglass")
                        .labelStyle(.titleAndIcon)
                        .padding(.horizontal, 4)
                }
                .disabled(almacen.analizando || almacen.limpiando)
                .help("Revisa todo el Mac en busca de cosas que se pueden borrar")
            }
        }
        .sheet(isPresented: $mostrarConfirmacion) {
            HojaConfirmacion()
        }
        .sheet(isPresented: $mostrarMaximo) {
            HojaMaximo()
        }
        .sheet(item: $resultadoMostrado, onDismiss: {
            almacen.resultado = nil
        }) { r in
            HojaResultado(resultado: r)
        }
        .onChange(of: almacen.resultado?.id) { _, nuevoID in
            guard nuevoID != nil, let r = almacen.resultado else {
                resultadoMostrado = nil
                return
            }
            if mostrarMaximo || mostrarConfirmacion {
                mostrarMaximo = false
                mostrarConfirmacion = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    if almacen.resultado?.id == r.id {
                        resultadoMostrado = r
                    }
                }
            } else {
                resultadoMostrado = r
            }
        }
        .onAppear {
            almacen.actualizarDisco()
            // Opciones para probar la interfaz: `--analizar [categoría|explorador] [--detalle]`.
            // Ninguna opción abre la confirmación de limpieza: eso solo lo hace el usuario.
            let args = CommandLine.arguments
            if let i = args.firstIndex(of: "--analizar") {
                almacen.analizar()
                if i + 1 < args.count, let c = Categoria(rawValue: args[i + 1]) { almacen.seccion = .categoria(c) }
                if i + 1 < args.count, args[i + 1] == "explorador" { almacen.seccion = .explorador }
            }
        }
        // Al volver a la app (desde Ajustes, por ejemplo) se vuelve a mirar el disco y el «Acceso total al disco».
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            almacen.alVolverALaApp()
        }
        .onChange(of: almacen.analizado) { _, listo in
            let args = CommandLine.arguments
            guard listo else { return }
            if args.contains("--detalle"), case .categoria(let c) = almacen.seccion ?? .resumen {
                almacen.detalle = almacen.elementos(de: c).sorted { $0.tamano > $1.tamano }.first?.id
            }
        }
    }
}

struct BarraLateral: View {
    @EnvironmentObject var almacen: Almacen
    /// La fila elegida, aparte de `almacen.seccion`: macOS cambia la selección de la lista mientras SwiftUI actualiza la
    /// vista, y publicar ahí el cambio del almacén congela la ventana (o la deja en blanco). Se le pasa justo después.
    @EstadoVista private var seleccion: Seccion? = .resumen

    var body: some View {
        List(selection: $seleccion) {
            Section {
                Label("Resumen", systemImage: "gauge.with.dots.needle.67percent")
                    .tag(Seccion.resumen)
                Label("Explorador de espacio", systemImage: "chart.bar.doc.horizontal")
                    .tag(Seccion.explorador)
                Label("Datos del sistema", systemImage: "gearshape.2")
                    .tag(Seccion.sistema)
            }
            if almacen.analizado || almacen.analizando {
                Section("Lo que encontré") {
                    ForEach(Categoria.allCases) { c in
                        let total = almacen.total(de: c)
                        HStack {
                            Label(c.titulo, systemImage: c.icono)
                                .lineLimit(1)
                            Spacer()
                            if total > 0 {
                                Text(Formato.bytes(total))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tag(Seccion.categoria(c))
                        .opacity(total > 0 ? 1 : 0.45)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .frame(minHeight: 0, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom) {
            MiniDisco()
                .padding(12)
        }
        .onAppear { seleccion = almacen.seccion }
        .onChange(of: seleccion) { _, nueva in
            guard nueva != almacen.seccion else { return }
            DispatchQueue.main.async { almacen.seccion = nueva }
        }
        // Lo que cambia la sección desde otro sitio («Ver el desglose», al terminar de limpiar…) se refleja en la lista.
        .onChange(of: almacen.seccion) { _, nueva in
            if nueva != seleccion { seleccion = nueva }
        }
    }
}

struct MiniDisco: View {
    @EnvironmentObject var almacen: Almacen

    private static let nombreVolumen: String = {
        (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? "Macintosh HD"
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "internaldrive.fill")
                Text(Self.nombreVolumen).font(.caption.weight(.semibold))
                Spacer()
            }
            BarraDisco(fraccion: almacen.disco.fraccionUsada, extra: 0, purgable: almacen.disco.fraccionPurgable)
                .frame(height: 6)
            Text("\(Formato.bytes(almacen.disco.libre)) libres de \(Formato.bytes(almacen.disco.total))")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Barra de uso del disco. `extra` marca en verde lo que se liberaría al limpiar, y `purgable`, más claro,
/// lo ocupado que macOS puede soltar por su cuenta (va al final de lo usado).
struct BarraDisco: View {
    var fraccion: Double
    var extra: Double
    var purgable: Double = 0

    var color: Color {
        fraccion > 0.9 ? .red : fraccion > 0.8 ? .orange : .accentColor
    }

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                if purgable > 0 {
                    Rectangle().fill(color.gradient)
                        .frame(width: g.size.width * min(1, max(0, fraccion - purgable)))
                    Rectangle().fill(color.opacity(0.35))
                        .frame(width: g.size.width * min(fraccion, purgable))
                        .offset(x: g.size.width * max(0, fraccion - purgable))
                } else {
                    Capsule().fill(color.gradient)
                        .frame(width: g.size.width * min(1, fraccion))
                }
                if extra > 0 {
                    Rectangle().fill(Color.green.gradient)
                        .frame(width: g.size.width * min(fraccion, extra))
                        .offset(x: g.size.width * max(0, fraccion - extra))
                }
            }
            .clipShape(Capsule())
        }
    }
}

struct BarraLimpiar: View {
    @EnvironmentObject var almacen: Almacen
    @Binding var mostrarConfirmacion: Bool
    @Binding var mostrarMaximo: Bool

    var body: some View {
        let seleccion = almacen.efectivos
        let delicados = seleccion.filter { $0.riesgo != .seguro }.count
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(seleccion.isEmpty ? "Nada seleccionado" : "Seleccionado: libera \(Formato.bytes(almacen.bytesSeleccionados))")
                    .font(.title3.weight(.semibold))
                    .contentTransition(.numericText())
                Group {
                    if seleccion.isEmpty {
                        Text("Marca lo que quieras borrar en cada categoría.")
                    } else if delicados > 0 {
                        Text("\(seleccion.count) \(seleccion.count == 1 ? "elemento" : "elementos") · \(delicados) para revisar antes")
                            .foregroundStyle(.orange)
                    } else {
                        Text("\(seleccion.count) \(seleccion.count == 1 ? "elemento, seguro" : "elementos, todos seguros")")
                            .foregroundStyle(.green)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if almacen.comprobando { ProgressView().controlSize(.small) }
            Button {
                mostrarMaximo = true
            } label: {
                Label("Liberar al máximo", systemImage: "bolt.fill")
            }
            .controlSize(.large)
            .disabled(almacen.analizando || almacen.limpiando)
            .help("Te enseña todo lo Seguro por niveles (lo que se regenera, lo que se comprime, lo que se vuelve a descargar) y lo que cuesta cada uno antes de limpiar. Lo que puede ser valioso nunca se marca.")
            Button {
                mostrarConfirmacion = true
            } label: {
                Label("Limpiar", systemImage: "sparkles")
                    .frame(minWidth: 110)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(seleccion.isEmpty || almacen.analizando || almacen.limpiando)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .animation(.default, value: almacen.bytesSeleccionados)
    }
}
