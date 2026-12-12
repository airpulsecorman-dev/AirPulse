# Android Baseline de Rendimiento

## Identificación

- Fecha de medición: 2026-12-12
- Dispositivo Android: No medido
- Versión de Android: No medido
- Flutter: 3.44.0
- Dart: 3.12.0
- Rama: main
- Commit: 99b976b
- Estado inicial de Git: limpio
- Tamaño real de la biblioteca: No medido

## Metodología

Se agregó instrumentación de solo diagnóstico, sin modificar el flujo funcional ni los contratos públicos.
Los eventos usan el identificador `[AIRPULSE_PERF]` y incluyen operación, plataforma, duración, cantidades y estado.
Las mediciones en tiempo real requieren ejecutar AirPulse en Android y revisar el log de desarrollo.

No se ejecutaron mediciones físicas Android porque `adb devices` no mostró ningún dispositivo conectado.
Por lo tanto, ninguna cifra de rendimiento física se presenta como resultado medido.

## Instrumentación aplicada

- Carga de biblioteca: solicitud, permisos, canciones, agrupación de álbumes y artistas.
- MediaStore: consulta, filtrado y construcción de modelos.
- Carátulas: inicio y fin de `queryArtwork`, archivos creados o reutilizados y concurrencia máxima.
- Búsqueda: tiempo de filtrado, canciones examinadas y cantidad de resultados.
- Android Auto: catálogo, raíz, categorías, canciones, álbumes, artistas y búsqueda.

Los temporizadores usan `Stopwatch` y los eventos se registran con `dart:developer`.
No se modificaron dependencias, archivos de configuración Android, esquemas SQLite ni flujos de reproducción.

## Tabla de resultados

| Operación | Cantidad | Tiempo medido | Memoria | Observaciones |
|---|---|---|---|---|
| Carga de biblioteca | No medido | No medido | No medido | Instrumentada; requiere dispositivo Android |
| Consulta MediaStore | No medido | No medido | No medido | Instrumentada; requiere dispositivo Android |
| Carátulas | No medido | No medido | No medido | Instrumentadas consultas, creación/reuso y concurrencia |
| Búsqueda | No medido | No medido | No medido | Instrumentado el filtrado local del provider |
| Favoritos | No medido | No medido | No medido | Pendiente de ejecución manual |
| Playlists | No medido | No medido | No medido | Pendiente de ejecución manual |
| Android Auto raíz | No medido | No medido | No medido | Instrumentada; requiere entorno Android compatible |
| Android Auto búsqueda | No medido | No medido | No medido | Instrumentada; requiere entorno Android compatible |

## Operaciones repetidas identificadas

- `getChildren()` llama `_loadCatalog()` antes de resolver todas las categorías, por lo que puede consultar la biblioteca completa en cada navegación.
- `getAllAlbums()` vuelve a ejecutar `getAllSongs()` cuando no recibe una lista de canciones.
- `getAllArtists()` vuelve a ejecutar `getAllSongs()` cuando no recibe una lista de canciones.
- Android Auto resuelve álbumes y artistas consultando sus colecciones completas al navegar por detalles.
- La búsqueda del provider filtra los datos ya cargados en Dart.
- `LibraryLocalSource.searchSongs()` vuelve a llamar `fetchSongs()` y después realiza el filtrado.

Estas observaciones son hallazgos de código; no se presentan como tiempos medidos.

## Pruebas ejecutadas

- `flutter analyze lib test`: no encontró errores en los archivos de código, pero informó 18 issues preexistentes (warning/info), por lo que el comando terminó con código distinto de cero.
- `flutter test test/library_loading_test.dart test/android_auto_test.dart test/library_load_result_test.dart test/library_load_coordinator_test.dart`: 67 pruebas pasaron.
- Suite completa `flutter test`: 67 pruebas relevantes pasaron y una prueba dejó de pasar:
  - `test/widget_test.dart`: prueba plantilla “Counter increments smoke test” falla porque `FavoritesRepository` no está registrado en GetIt.
- `flutter analyze`: el análisis global fue contaminado por archivos generados bajo `build/ios/SourcePackages` y no fue una señal válida del proyecto fuente.
- `adb devices`: no hay dispositivos Android conectados.

## Pruebas manuales pendientes

Todas las mediciones físicas Android están pendientes: A-T del plan, memoria, jank, biblioteca real, reproducción, favoritos, playlists y Android Auto.

## Problemas y limitaciones

- Sin dispositivo Android no es posible obtener tiempos reales ni memoria.
- DevTools y Android Studio Profiler no pudieron ejecutarse sin el dispositivo.
- El tamaño real de la biblioteca no se conoce.
- No se pueden afirmar los tiempos nativos efectivos de `queryArtwork`; solo se mide la llamada de AirPulse.
- No hay mediciones de memoria Dart, memoria nativa ni GC.
- La prueba `widget_test.dart` requiere configuración de dependencias o una actualización fuera del alcance de esta fase.

## Riesgos para la siguiente fase

- La navegación Android Auto puede ejecutar cargas completas repetidas.
- Las búsquedas locales podrían recorrer colecciones completas.
- Las carátulas pueden tener concurrencia alta durante cargas de listas.
- Las mediciones deberán repetirse en varios estados de caché y con una biblioteca conocida.

## Protección funcional

La instrumentación no cambia reproducción, biblioteca, favoritos, playlists ni Android Auto.
No se introdujo Rust, FFI, isolates, dependencias nuevas ni cambios de configuración Android.
