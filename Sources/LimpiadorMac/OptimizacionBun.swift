import Darwin
import Foundation

extension Escaner {
    /// Los paquetes de Bun e instalaciones locales comparten bloques. Una sola
    /// alternativa en Máximo evita seleccionar capas independientes de un clon.
    func optimizarBunMaximo(_ c: Contexto) -> [Elemento] {
        let cache = Rutas.enHome(".bun/install/cache").path
        guard OptimizacionBun.directorio(cache), c.procesos.fiable else { return [] }
        let candidatas = Set(c.indice.artefactos.filter { $0.tipo == .node }.map(\.ruta))
        let modulos = candidatas.sorted().filter { OptimizacionBun.instalacion($0, procesos: c.procesos) }
        guard !modulos.isEmpty else { return [] }
        let raices = [cache] + modulos
        guard let elemento = OptimizacionBun.analizar(raices: raices, grupos: c.indice.clonesDeBun(raices),
                                                      privados: c.indice.privadosNode, procesos: c.procesos)
        else { return [] }
        return [elemento]
    }
}

enum OptimizacionBun {
    fileprivate struct Archivo: Sendable {
        let ruta: String
        let estado: Compresor.EstadoArchivo

        var paraClonar: Clonacion.Archivo {
            .init(ruta: ruta, tamano: estado.tamano, modificado: estado.modificado)
        }

        func vigente() -> Bool {
            guard let actual = Compresor.EstadoArchivo(ruta: ruta), actual.sinCambios(desde: estado),
                  Rutas.real(URL(fileURLWithPath: ruta)) == ruta else { return false }
            return true
        }
    }

    fileprivate struct Par: Sendable {
        let fuente: Archivo
        let copia: Archivo
    }

    /// Identidad estable de la selección. Ningún recorrido durante la ejecución
    /// incorpora candidatos que no figuraban en la previsión original.
    final class Plan: Hashable, Sendable {
        let raices: [String]
        let prevision: PrevisionCompresion
        fileprivate let compartidos: [[Archivo]]
        fileprivate let parches: [Par]
        fileprivate let privados: PrevisionCompresion
        fileprivate let marcadores: [Archivo]
        var compresion: Compresion {
            Compresion(raices: raices, minDias: Escaner.esperaProyecto / 86_400, bun: self)
        }

        fileprivate init(raices: [String], compartidos: [[Archivo]], parches: [Par],
                         privados: PrevisionCompresion, prevision: PrevisionCompresion, marcadores: [Archivo]) {
            self.raices = raices
            self.compartidos = compartidos
            self.parches = parches
            self.privados = privados
            self.prevision = prevision
            self.marcadores = marcadores
        }
        static func == (a: Plan, b: Plan) -> Bool { a === b }
        func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }
    }

    private static let uso = EnUso.programas(nombre: "Bun", ejecutables: ["bun", "bunx"])
    // Cada grupo realiza tres lecturas de descriptores de todo el sistema.
    // Priorizar los más grandes y continuar con los demás en análisis posteriores.
    private static let maxGrupos = 256
    private static let maxPares = 4096

    fileprivate static func directorio(_ ruta: String) -> Bool {
        let url = URL(fileURLWithPath: ruta)
        return ruta.hasPrefix(Rutas.home.path + "/") && !Evaluador.pareceRespaldo(ruta)
            && BibliotecaDePrueba.propio(ruta, carpeta: true)
            && Rutas.real(url) == ruta && Seguridad.sePuedeModificar(url)
    }

    static func bloqueo(_ modulos: String) -> String? {
        let proyecto = Rutas.padre(modulos)
        return ["bun.lock", "bun.lockb"].map { proyecto + "/" + $0 }.first {
            BibliotecaDePrueba.propio($0, carpeta: false)
        }
    }

    fileprivate static func instalacion(_ modulos: String, procesos: Procesos) -> Bool {
        let proyecto = Rutas.padre(modulos)
        return modulos.hasSuffix("/node_modules") && !proyecto.contains("/node_modules/")
            && directorio(modulos) && bloqueo(modulos) != nil
            && Escaner.bloqueoNode(modulos, raiz: proyecto)
            && procesos.quienUsa(.proyecto(nombre: Rutas.nombre(proyecto), raiz: proyecto)) == nil
    }

    static func enUso(_ plan: Plan, procesos: Procesos) -> String? {
        guard procesos.fiable else { return "No se pudo comprobar la actividad de Bun" }
        if let quien = procesos.quienUsa(uso) { return quien }
        for raiz in plan.raices {
            if let quien = procesos.quienUsa(.rutas(nombre: "Bun", raiz: raiz)) { return quien }
            if raiz.hasSuffix("/node_modules"),
               let quien = procesos.quienUsa(.proyecto(nombre: "Bun", raiz: Rutas.padre(raiz))) { return quien }
        }
        return nil
    }

    static func conflicto(_ plan: Plan, borradas: Set<String>) -> Bool {
        guard !borradas.isEmpty else { return false }
        let raices = Set(plan.raices.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
        return borradas.contains { ruta in
            let p = ruta.precomposedStringWithCanonicalMapping.lowercased()
            return raices.contains(p) || Totales.dentroDe(p, raices) || raices.contains { $0.hasPrefix(p + "/") }
        }
    }

    static func permite(_ el: Elemento, maximo: Bool, procesos: Procesos) -> Bool {
        guard case .comprimir(let c) = el.accion, let plan = c.bun else { return true }
        return maximo && el.marcable && el.nivel == .maximo && el.riesgo == .seguro && el.enUso == uso
            && el.rutas.map(\.path) == plan.raices && c == plan.compresion && plan.prevision === el.prevision
            && enUso(plan, procesos: procesos) == nil && vigente(plan)
    }

    private static func vigente(_ plan: Plan) -> Bool {
        plan.raices.allSatisfy(directorio) && plan.marcadores.allSatisfy { $0.vigente() }
    }

    /// El archivo homólogo de la caché sin parche, también para @ámbito/paquete.
    /// Nunca quitar el sufijo de un nombre de archivo dentro del paquete.
    static func sinParche(_ ruta: String, cache: String) -> String? {
        guard ruta.hasPrefix(cache + "/") else { return nil }
        var partes = ruta.dropFirst(cache.count + 1).split(separator: "/").map(String.init)
        let i = partes.first?.hasPrefix("@") == true ? 1 : 0
        guard partes.count > i + 1, partes.allSatisfy({ !$0.hasPrefix(".") }),
              let separador = partes[i].range(of: "@@@1_patch_hash="),
              partes[i][..<separador.lowerBound].contains("@") else { return nil }
        let hash = partes[i][separador.upperBound...]
        guard (1...16).contains(hash.count), hash.allSatisfy(\.isHexDigit) else { return nil }
        partes[i] = String(partes[i][..<separador.lowerBound]) + "@@@1"
        return cache + "/" + partes.joined(separator: "/")
    }

    private static func archivo(_ ruta: String, raiz: String, limite: Int, procesos: Procesos) -> Archivo? {
        guard ruta.hasPrefix(raiz + "/") else { return nil }
        let componentes = ruta.dropFirst(raiz.count + 1).split(separator: "/")
        guard componentes.count >= 2, componentes.allSatisfy({
            !$0.hasPrefix(".") && !$0.hasSuffix(".app") && !Seguridad.nombreProtegido(String($0))
        }), !Compresor.extensionesExcluidas.contains((ruta as NSString).pathExtension.lowercased()),
              !ruta.hasSuffix("-wal"), !ruta.hasSuffix("-shm"), !ruta.hasSuffix("-journal"),
              let e = Compresor.EstadoArchivo(ruta: ruta), e.esRegular, e.enlaces == 1,
              e.dueno == getuid(), e.modo & S_IRUSR != 0, e.banderas & (Clonador.banderasProhibidas | UInt32(UF_COMPRESSED)) == 0,
              e.ocupa > 0, e.tamano > 0, e.tamano <= Compresor.tamanoMaximo,
              e.modificado.s <= limite, !Compresor.mirarCtime || e.cambiado.s <= limite,
              Rutas.real(URL(fileURLWithPath: ruta)) == ruta,
              procesos.abiertos.hayAbierto(rutaReal: ruta) == nil else { return nil }
        return Archivo(ruta: ruta, estado: e)
    }

    private static func mismoGrupo(_ archivos: [Archivo]) -> Bool {
        guard let primero = archivos.first, let id = Privado.consultar(primero.ruta)?.clon, id != 0,
              Set(archivos.map { $0.estado.inodo }).count == archivos.count else { return false }
        return archivos.allSatisfy { a in
            guard a.estado.dispositivo == primero.estado.dispositivo, a.estado.tamano == primero.estado.tamano,
                  a.estado.ocupa == primero.estado.ocupa, let info = Privado.consultar(a.ruta) else { return false }
            return info.clon == id && Int(info.copias) == archivos.count && info.privado == 0
        }
    }

    static func analizar(raices: [String], grupos: [(rutas: [String], bytes: Int64)],
                         privados: [String], procesos: Procesos, ahora: Date = Date()) -> Elemento? {
        guard let cache = raices.first, cache.hasSuffix("/.bun/install/cache"), directorio(cache),
              procesos.fiable, procesos.quienUsa(uso) == nil,
              procesos.quienUsa(.rutas(nombre: "Bun", raiz: cache)) == nil else { return nil }
        let modulos = raices.dropFirst().filter { instalacion($0, procesos: procesos) }
        guard !modulos.isEmpty else { return nil }
        let limite = Int(ahora.timeIntervalSince1970 - Escaner.esperaProyecto)
        var compartidos = [[Archivo]](), pares = [Par]()
        var piezas = [PrevisionCompresion.Archivo](), propias = [PrevisionCompresion.Archivo]()
        var vistas = Set<String>(), usadas = Set<String>()
        var ocupan: Int64 = 0, ocupanPropias: Int64 = 0
        var ultimo = 0

        func registrar(_ a: Archivo, ahorro: Int64) {
            piezas.append(.init(ruta: a.ruta, ahorro: ahorro, estado: a.estado))
            ocupan += a.estado.ocupa
            ultimo = max(ultimo, a.estado.modificado.s)
            vistas.insert(a.ruta)
        }
        // Los grupos del índice vienen ordenados por tamaño. Una estimación por
        // contenido físico y una sola entrada con ahorro por grupo completo.
        var muestras = 0, comparaciones = 0
        for g in grupos {
            let comprimir = g.bytes >= 8192 && compartidos.count < maxGrupos && muestras < maxGrupos * 4
            guard let primera = g.rutas.first, primera.hasPrefix(cache + "/"),
                  (2...32).contains(g.rutas.count) else { continue }
            let original = pares.count < maxPares && comparaciones < maxPares * 2 && primera.contains("_patch_hash=")
                ? sinParche(primera, cache: cache) : nil
            guard comprimir || original != nil else { continue }
            var archivos = [Archivo](), instaladas = Set<String>()
            for ruta in g.rutas {
                guard let raiz = ruta.hasPrefix(cache + "/") ? cache : modulos.first(where: { ruta.hasPrefix($0 + "/") }),
                      let a = archivo(ruta, raiz: raiz, limite: limite, procesos: procesos) else { break }
                if raiz != cache { instaladas.insert(raiz) }
                archivos.append(a)
            }
            guard archivos.count == g.rutas.count, !instaladas.isEmpty, mismoGrupo(archivos),
                  !archivos.contains(where: { vistas.contains($0.ruta) }) else { continue }
            let a = archivos[0]
            if comprimir && a.estado.tamano >= Compresor.tamanoMinimo {
                muestras += 1
                let ahorro = Compresor.estimar(a.ruta, tamano: a.estado.tamano, ocupa: a.estado.ocupa)
                if ahorro > 0 {
                    compartidos.append(archivos)
                    registrar(a, ahorro: ahorro)
                    vistas.formUnion(archivos.map(\.ruta))
                    usadas.formUnion(instaladas)
                }
            }
            guard let original, !vistas.contains(original),
                  let b = archivo(original, raiz: cache, limite: limite, procesos: procesos),
                  b.estado.tamano == a.estado.tamano, b.estado.dispositivo == a.estado.dispositivo,
                  Privado.consultar(b.ruta)?.privado == b.estado.ocupa else { continue }
            comparaciones += 1
            guard let hash = Huella.sha256(URL(fileURLWithPath: a.ruta)),
                  hash == Huella.sha256(URL(fileURLWithPath: b.ruta)), a.vigente(), b.vigente() else { continue }
            pares.append(Par(fuente: a, copia: b))
            registrar(b, ahorro: b.estado.ocupa)
            usadas.formUnion(instaladas)
        }

        for ruta in privados where !vistas.contains(ruta) {
            guard let raiz = modulos.first(where: { ruta.hasPrefix($0 + "/") }),
                  let a = archivo(ruta, raiz: raiz, limite: limite, procesos: procesos),
                  a.estado.tamano >= Compresor.tamanoMinimo, a.estado.ocupa >= 8192,
                  Privado.consultar(ruta)?.privado == a.estado.ocupa else { continue }
            let ahorro = Compresor.estimar(ruta, tamano: a.estado.tamano, ocupa: a.estado.ocupa)
            guard ahorro > 0 else { continue }
            registrar(a, ahorro: ahorro)
            propias.append(.init(ruta: ruta, ahorro: ahorro, estado: a.estado))
            ocupanPropias += a.estado.ocupa
            usadas.insert(raiz)
        }

        guard !piezas.isEmpty else { return nil }
        var marcadores = [Archivo]()
        for raiz in usadas {
            guard let lock = bloqueo(raiz) else { return nil }
            for p in [lock, Rutas.padre(raiz) + "/package.json"] {
                guard let e = Compresor.EstadoArchivo(ruta: p), e.esRegular, e.enlaces == 1, e.dueno == getuid(),
                      e.banderas & UInt32(SF_DATALESS) == 0, Rutas.real(URL(fileURLWithPath: p)) == p else { return nil }
                marcadores.append(Archivo(ruta: p, estado: e))
            }
        }
        let plan = Plan(raices: [cache] + usadas.sorted(), compartidos: compartidos, parches: pares,
                        privados: PrevisionCompresion(propias, ocupan: ocupanPropias),
                        prevision: PrevisionCompresion(piezas, ocupan: ocupan), marcadores: marcadores)
        guard enUso(plan, procesos: procesos) == nil else { return nil }
        return Elemento(nombre: "Optimizar Bun conservando las dependencias",
                        detalle: "Grupos APFS (\(Formato.numero(compartidos.count))), archivos privados (\(Formato.numero(propias.count))) y copias idénticas de paquetes con parches (\(Formato.numero(pares.count))). Se priorizan los archivos más grandes.",
                        consecuencia: "Se mantienen las instalaciones y las diferencias de cada parche. Bun puede volver a escribir los paquetes al actualizarlos.",
                        rutas: plan.raices.map { URL(fileURLWithPath: $0) }, tamanoFijo: plan.prevision.ahorro,
                        ultimoUso: Date(timeIntervalSince1970: Double(ultimo)), categoria: .comprimir, riesgo: .seguro,
                        seleccionado: true, accion: .comprimir(plan.compresion),
                        motivos: [.bien("externaldrive", "Bloques de Bun", "Cada grupo de clones completo se cuenta una sola vez.")],
                        enUso: uso, dueno: "Bun", nivel: .maximo, costes: [.tiempoCPU], prevision: plan.prevision)
    }

    static func ejecutar(_ plan: Plan, progreso: (Int, Int, Int64) -> Void,
                         cancelado: () -> Bool, enUso: () -> String?, omitirArboles: Set<String>) -> Compresor.Resultado {
        var resultado = Compresor.Resultado()
        guard !conflicto(plan, borradas: omitirArboles), vigente(plan) else {
            resultado.cambiaron = plan.prevision.archivos.count
            return resultado
        }
        let total = plan.prevision.archivos.count
        var hechos = 0
        var nuevasFuentes = [String: Archivo]()
        let fuentes = Set(plan.parches.map { $0.fuente.ruta })
        func parar() -> Bool {
            if cancelado() { resultado.detenido = true; return true }
            if let quien = enUso() { resultado.enUsoPor = quien; return true }
            if !vigente(plan) { resultado.cambiaron += total - hechos; return true }
            return false
        }
        func anotar(_ raiz: String, cantidad: Int, ahorro: Int64) {
            resultado.comprimidos += cantidad
            resultado.ahorro += ahorro
            let anterior = resultado.porRaiz[raiz] ?? (0, 0)
            resultado.porRaiz[raiz] = (anterior.0 + cantidad, anterior.1 + ahorro)
        }

        // Comprimir antes de unir. Si se unen primero, la nueva referencia
        // volvería incompleto el grupo previamente comprobado.
        for (i, grupo) in plan.compartidos.enumerated() {
            if i % 8 == 0 && parar() { return resultado }
            if cancelado() { resultado.detenido = true; return resultado }
            defer { hechos += 1; progreso(hechos, total, resultado.ahorro) }
            guard grupo.allSatisfy({ $0.vigente() }), mismoGrupo(grupo) else {
                resultado.cambiaron += 1
                continue
            }
            let r = Compresor.comprimirGrupoDeClones(rutas: grupo.map(\.ruta), apps: false, cancelado: cancelado)
            resultado.fallos += r.fallos
            if r.comprimidos > 0 {
                anotar(plan.raices[0], cantidad: 1, ahorro: r.ahorro)
                if fuentes.contains(grupo[0].ruta), let nuevo = Compresor.EstadoArchivo(ruta: grupo[0].ruta),
                   nuevo.banderas & UInt32(UF_COMPRESSED) != 0, nuevo.tamano == grupo[0].estado.tamano,
                   nuevo.modificado == grupo[0].estado.modificado {
                    nuevasFuentes[grupo[0].ruta] = Archivo(ruta: grupo[0].ruta, estado: nuevo)
                }
            } else if r.fallos.isEmpty { resultado.noSeDejaron += 1 }
        }

        for desde in stride(from: 0, to: plan.parches.count, by: Compresor.archivosPorLote) {
            if parar() { return resultado }
            let lote = plan.parches[desde..<min(desde + Compresor.archivosPorLote, plan.parches.count)]
            var grupos = [Clonacion]()
            for par in lote {
                let fuente = nuevasFuentes[par.fuente.ruta] ?? par.fuente
                guard fuente.vigente(), par.copia.vigente(),
                      Privado.consultar(par.copia.ruta)?.privado == par.copia.estado.ocupa else {
                    resultado.cambiaron += 1
                    continue
                }
                grupos.append(Clonacion(original: fuente.paraClonar, copias: [par.copia.paraClonar]))
            }
            if var primero = grupos.first {
                primero.otros = Array(grupos.dropFirst())
                let r = Clonador.unir(primero)
                if !r.unidas.isEmpty { anotar(plan.raices[0], cantidad: r.unidas.count, ahorro: r.ahorro) }
                resultado.fallos += r.fallos
                resultado.copiasGuardadas += r.copiasGuardadas
                resultado.cambiaron += r.cambiaron
                resultado.abiertos += r.abiertas
            }
            hechos += lote.count
            progreso(hechos, total, resultado.ahorro)
        }
        if !plan.privados.archivos.isEmpty && !parar() {
            let c = Compresion(raices: Array(plan.raices.dropFirst()), minDias: Escaner.esperaProyecto / 86_400)
            let r = Compresor.comprimir(c, progreso: { n, _, ahorro in
                progreso(hechos + n, total, resultado.ahorro + ahorro)
            }, cancelado: cancelado, enUso: enUso, prevision: plan.privados)
            resultado.comprimidos += r.comprimidos
            resultado.ahorro += r.ahorro
            resultado.porRaiz.merge(r.porRaiz) { ($0.archivos + $1.archivos, $0.ahorro + $1.ahorro) }
            resultado.fallos += r.fallos
            resultado.copiasGuardadas += r.copiasGuardadas
            resultado.cambiaron += r.cambiaron
            resultado.abiertos += r.abiertos
            resultado.noSeDejaron += r.noSeDejaron
            resultado.enUsoPor = r.enUsoPor
            resultado.detenido = r.detenido
            resultado.sinEspacio = r.sinEspacio
        }
        if cancelado() { resultado.detenido = true }
        return resultado
    }
}
