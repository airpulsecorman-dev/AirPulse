package corman.air.pulse.airpulse;

import android.app.Activity;
import android.content.ContentResolver;
import android.content.ContentUris;
import android.content.Intent;
import android.content.IntentSender;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.MediaStore;
import com.ryanheise.audioservice.AudioServiceActivity;
import com.ngrok.Session;
import com.ngrok.Forwarder;
import java.net.URL;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;
import java.io.File;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class MainActivity extends AudioServiceActivity {
    private static boolean ngrokLibLoaded = false;
    private static UnsatisfiedLinkError ngrokLibError = null;

    static {
        try {
            System.loadLibrary("ngrok_java");
            ngrokLibLoaded = true;
        } catch (UnsatisfiedLinkError e) {
            ngrokLibError = e;
        }
    }

    private static final String VOLUME_CHANNEL = "com.airpulse/volume";
    private static final String LIBRARY_CHANNEL = "com.airpulse/library";
    private static final String NGROK_CHANNEL = "com.airpulse/ngrok";
    private static final int REQUEST_DELETE = 42;

    private VolumeListener volumeListener;
    private MethodChannel volumeChannel;
    private MethodChannel.Result pendingDeleteResult;
    private List<String> pendingDeleteUriSongIds;
    private List<String> pendingDeleteDirectSongIds;
    private int pendingDeleteSongCount;

    // ngrok state
    private Session ngrokSession;
    private Forwarder.Endpoint ngrokTunnel;
    private final ExecutorService ngrokExecutor = Executors.newSingleThreadExecutor();

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
    }

    @Override
    public void configureFlutterEngine(FlutterEngine flutterEngine) {
        super.configureFlutterEngine(flutterEngine);

        // ── Canal de volumen ──────────────────────────────────────────────────
        volumeChannel = new MethodChannel(
                flutterEngine.getDartExecutor().getBinaryMessenger(), VOLUME_CHANNEL);
        volumeChannel.setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "startVolumeListener":
                    startVolumeListener();
                    result.success(null);
                    break;
                case "stopVolumeListener":
                    stopVolumeListener();
                    result.success(null);
                    break;
                case "setVolume":
                    Double volume = call.argument("volume");
                    if (volume != null && volumeListener != null) {
                        volumeListener.setVolume(volume.floatValue());
                    }
                    result.success(null);
                    break;
                default:
                    result.notImplemented();
            }
        });

        // ── Canal de biblioteca (borrado) ─────────────────────────────────────
        MethodChannel libraryChannel = new MethodChannel(
                flutterEngine.getDartExecutor().getBinaryMessenger(), LIBRARY_CHANNEL);
        libraryChannel.setMethodCallHandler((call, result) -> {
            if ("deleteSongs".equals(call.method)) {
                List<String> filePaths = call.argument("filePaths");
                List<String> songIds = call.argument("songIds");
                if (filePaths == null)
                    filePaths = new ArrayList<>();
                if (songIds == null)
                    songIds = new ArrayList<>();
                deleteSongsNative(filePaths, songIds, result);
            } else {
                result.notImplemented();
            }
        });

        // ── Canal ngrok (túnel HTTPS) ─────────────────────────────────────────
        MethodChannel ngrokChannel = new MethodChannel(
                flutterEngine.getDartExecutor().getBinaryMessenger(), NGROK_CHANNEL);
        ngrokChannel.setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "startTunnel": {
                    if (!ngrokLibLoaded) {
                        result.error("NGROK_UNAVAILABLE",
                                "ngrok native library not available on this device: " +
                                (ngrokLibError != null ? ngrokLibError.getMessage() : "unknown"), null);
                        return;
                    }
                    Integer port = call.argument("port");
                    String authtoken = call.argument("authtoken");
                    if (port == null || authtoken == null) {
                        result.error("INVALID_ARGS", "port and authtoken required", null);
                        return;
                    }
                    ngrokExecutor.execute(() -> {
                        try {
                            stopNgrok();
                            ngrokSession = Session.withAuthtoken(authtoken).connect();
                            ngrokTunnel = ngrokSession.forwardHttp(
                                    ngrokSession.httpEndpoint(),
                                    new URL("http://localhost:" + port));
                            final String tunnelUrl = ngrokTunnel.getUrl();
                            runOnUiThread(() -> result.success(tunnelUrl));
                        } catch (Exception e) {
                            runOnUiThread(() -> result.error("NGROK_ERROR", e.getMessage(), null));
                        }
                    });
                    break;
                }
                case "stopTunnel":
                    ngrokExecutor.execute(() -> {
                        stopNgrok();
                        runOnUiThread(() -> result.success(null));
                    });
                    break;
                default:
                    result.notImplemented();
            }
        });
    }

    private void stopNgrok() {
        try {
            if (ngrokTunnel != null) {
                ngrokTunnel.close();
                ngrokTunnel = null;
            }
        } catch (Exception ignored) {
        }
        try {
            if (ngrokSession != null) {
                ngrokSession.close();
                ngrokSession = null;
            }
        } catch (Exception ignored) {
        }
    }

    private void deleteSongsNative(List<String> filePaths, List<String> songIds,
            MethodChannel.Result result) {
        if (pendingDeleteResult != null) {
            result.success(deleteSongsResult(
                    "rejected",
                    new ArrayList<>(),
                    "Another song deletion is awaiting confirmation."));
            return;
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            List<Uri> uris = new ArrayList<>();
            List<String> uriSongIds = new ArrayList<>();
            List<String> directlyDeletedSongIds = new ArrayList<>();
            ContentResolver resolver = getContentResolver();

            for (int i = 0; i < songIds.size(); i++) {
                try {
                    long id = Long.parseLong(songIds.get(i));
                    uris.add(ContentUris.withAppendedId(
                            MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id));
                    uriSongIds.add(songIds.get(i));
                } catch (NumberFormatException e) {
                    if (i < filePaths.size() && deleteByPath(filePaths.get(i))) {
                        directlyDeletedSongIds.add(songIds.get(i));
                    }
                }
            }

            if (!uris.isEmpty()) {
                try {
                    IntentSender intentSender = MediaStore.createDeleteRequest(resolver, uris).getIntentSender();
                    pendingDeleteResult = result;
                    pendingDeleteUriSongIds = uriSongIds;
                    pendingDeleteDirectSongIds = directlyDeletedSongIds;
                    pendingDeleteSongCount = songIds.size();
                    startIntentSenderForResult(intentSender, REQUEST_DELETE, null, 0, 0, 0);
                } catch (Exception e) {
                    result.success(deleteSongsResult(
                            directlyDeletedSongIds.isEmpty() ? "failed" : "partial",
                            directlyDeletedSongIds,
                            e.getMessage()));
                    pendingDeleteResult = null;
                    pendingDeleteUriSongIds = null;
                    pendingDeleteDirectSongIds = null;
                    pendingDeleteSongCount = 0;
                }
            } else {
                result.success(deleteSongsResult(
                        deletionStatus(directlyDeletedSongIds, songIds.size(), false),
                        directlyDeletedSongIds,
                        null));
            }
        } else {
            List<String> deletedSongIds = new ArrayList<>();
            for (int i = 0; i < filePaths.size(); i++) {
                if (deleteByPath(filePaths.get(i)) && i < songIds.size()) {
                    deletedSongIds.add(songIds.get(i));
                }
            }
            result.success(deleteSongsResult(
                    deletionStatus(deletedSongIds, songIds.size(), false),
                    deletedSongIds,
                    null));
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQUEST_DELETE && pendingDeleteResult != null) {
            List<String> deletedSongIds = new ArrayList<>(pendingDeleteDirectSongIds);
            boolean confirmed = resultCode == Activity.RESULT_OK;
            if (confirmed) {
                deletedSongIds.addAll(pendingDeleteUriSongIds);
            }
            String status = deletionStatus(
                    deletedSongIds,
                    pendingDeleteSongCount,
                    !confirmed);
            pendingDeleteResult.success(deleteSongsResult(status, deletedSongIds, null));
            pendingDeleteResult = null;
            pendingDeleteUriSongIds = null;
            pendingDeleteDirectSongIds = null;
            pendingDeleteSongCount = 0;
        }
    }

    private String deletionStatus(List<String> deletedSongIds, int requestedCount,
            boolean cancelled) {
        if (requestedCount == 0 || deletedSongIds.size() >= requestedCount) {
            return "completed";
        }
        if (!deletedSongIds.isEmpty()) {
            return "partial";
        }
        return cancelled ? "cancelled" : "failed";
    }

    private Map<String, Object> deleteSongsResult(String status,
            List<String> deletedSongIds, String message) {
        Map<String, Object> response = new HashMap<>();
        response.put("status", status);
        response.put("deletedSongIds", new ArrayList<>(deletedSongIds));
        if (message != null) {
            response.put("message", message);
        }
        return response;
    }

    private boolean deleteByPath(String path) {
        if (path == null || path.isEmpty())
            return false;
        try {
            File file = new File(path);
            return !file.exists() || file.delete();
        } catch (Exception e) {
            return false;
        }
    }

    private void startVolumeListener() {
        if (volumeListener == null) {
            volumeListener = new VolumeListener(this, volume -> {
                if (volumeChannel != null) {
                    volumeChannel.invokeMethod("onVolumeChanged",
                            java.util.Collections.singletonMap("volume", (double) volume));
                }
            });
            volumeListener.startListening();
        }
    }

    private void stopVolumeListener() {
        if (volumeListener != null) {
            volumeListener.stopListening();
            volumeListener = null;
        }
    }

    @Override
    protected void onDestroy() {
        stopVolumeListener();
        super.onDestroy();
    }
}
