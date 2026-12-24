# Run a game in an Android activity

`libmalphas_android_pal.so` has no activity of its own. Your app unpacks the files, passes the window and calls one step per frame. The device needs Android 12 (API 31), ARM64 and Vulkan 1.3.

## 1. Build the library

Install the Android NDK and SPIRV-Tools, then run this from the repository root.

```bash
pixi run build-android
pixi run build-android-shaders
pixi run bake-showcase
```

The first command writes `build/android-arm64-player/malphas_core_android.o`. [`android/CMakeLists.txt`](../android/CMakeLists.txt) links it into the library, and warns while configuring if it is missing. Configure again after you build the core.

Add the library to the CMake project of the app. `MALPHAS_ROOT` is your checkout of this repository.

```cmake
cmake_minimum_required(VERSION 3.22)
project(game C)
add_subdirectory(${MALPHAS_ROOT}/android malphas)
add_library(game SHARED game.c)
target_include_directories(game PRIVATE ${MALPHAS_ROOT}/pal ${MALPHAS_ROOT}/deps/stolas/pal)
target_link_libraries(game PRIVATE malphas_android_pal android)
```

## 2. Package and unpack the files

The engine opens files by path and cannot read inside an APK. Put these in the `assets/` folder of the app and copy them to its private storage before the first start.

| In `assets/` | From | How the engine finds it |
| --- | --- | --- |
| `shaders/` | `build/android-arm64-player/shaders/*.spv`, not `build/shaders/` | `shader_dir` |
| `scene.mpak` | `build/assets/showcase.mpak` or the pack of your project | `pak_path` |
| `luts/` | `assets/luts/*.bin` | The `MALPHAS_LUTS_DIR` environment variable |

Pass absolute paths. Without the shaders there is no renderer. Without the pack you see built-in shapes, and without the lookup tables the image has more noise. The log names each file that is missing.

## 3. Pass the window

`game.c` keeps the app in a static variable, so it outlives the window.

```c
#include <android/native_window_jni.h>
#include <jni.h>
#include "pal_android.h"

static MalphasAndroidApp* app;

JNIEXPORT jboolean JNICALL Java_com_example_game_GameActivity_attach(
    JNIEnv* env, jclass type, jobject surface, jint width, jint height, jstring shader_dir, jstring pak_path
) {
    (void)type;
    ANativeWindow* window = ANativeWindow_fromSurface(env, surface);
    int32_t rc = 0;
    if (app) {
        rc = malphas_android_attach_window(app, window, (uint32_t)width, (uint32_t)height);
    } else {
        const char* shaders = (*env)->GetStringUTFChars(env, shader_dir, NULL);
        const char* pak     = (*env)->GetStringUTFChars(env, pak_path, NULL);
        app = malphas_android_create(window, (uint32_t)width, (uint32_t)height, shaders, pak, NULL);
        (*env)->ReleaseStringUTFChars(env, shader_dir, shaders);
        (*env)->ReleaseStringUTFChars(env, pak_path, pak);
    }
    ANativeWindow_release(window); /* The Vulkan surface holds its own reference. */
    return app && rc == 0;
}

JNIEXPORT void JNICALL Java_com_example_game_GameActivity_detach(JNIEnv* env, jclass type) {
    (void)env; (void)type;
    malphas_android_detach_window(app);
}

JNIEXPORT jint JNICALL Java_com_example_game_GameActivity_step(JNIEnv* env, jclass type, jfloat dt_seconds) {
    (void)env; (void)type;
    return malphas_android_step(app, dt_seconds);
}

JNIEXPORT void JNICALL Java_com_example_game_GameActivity_touch(
    JNIEnv* env, jclass type, jint action, jint pointer_id, jfloat x, jfloat y
) {
    (void)env; (void)type;
    malphas_android_push_touch(app, (uint32_t)action, (uint32_t)pointer_id, x, y);
}

JNIEXPORT void JNICALL Java_com_example_game_GameActivity_destroy(JNIEnv* env, jclass type) {
    (void)env; (void)type;
    malphas_android_destroy(app);
    app = NULL;
}
```

`GameActivity.java` runs everything on the main thread. If you step on another thread, stop it before `surfaceDestroyed` returns: no other call may run during an attach or a detach.

```java
package com.example.game;

import android.app.Activity;
import android.content.res.AssetManager;
import android.os.Bundle;
import android.system.ErrnoException;
import android.system.Os;
import android.util.Log;
import android.view.Choreographer;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;

public class GameActivity extends Activity implements SurfaceHolder.Callback, Choreographer.FrameCallback {
    static { System.loadLibrary("game"); }

    static native boolean attach(Object surface, int width, int height, String shaderDir, String pakPath);
    static native void detach();
    static native int step(float dtSeconds);
    static native void touch(int action, int pointerId, float x, float y);
    static native void destroy();

    private boolean attached;
    private long lastFrame;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        try {
            unpack("shaders");
            unpack("luts");
            unpack("scene.mpak");
            Os.setenv("MALPHAS_LUTS_DIR", new File(getFilesDir(), "luts").getPath(), true);
        } catch (IOException | ErrnoException e) {
            throw new RuntimeException(e);
        }
        SurfaceView view = new SurfaceView(this);
        view.getHolder().addCallback(this);
        setContentView(view);
    }

    private void unpack(String name) throws IOException {
        AssetManager assets = getAssets();
        String[] children = assets.list(name);
        File target = new File(getFilesDir(), name);
        if (children.length > 0) {
            target.mkdirs();
            for (String child : children) unpack(name + "/" + child);
            return;
        }
        try (InputStream in = assets.open(name)) {
            Files.copy(in, target.toPath(), StandardCopyOption.REPLACE_EXISTING);
        }
    }

    @Override public void surfaceCreated(SurfaceHolder holder) {}

    /* Follows surfaceCreated, and runs again when the size changes. */
    @Override public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        File files = getFilesDir();
        boolean ok = attach(holder.getSurface(), width, height,
            new File(files, "shaders").getPath(), new File(files, "scene.mpak").getPath());
        if (ok && !attached) {
            lastFrame = 0;
            Choreographer.getInstance().postFrameCallback(this);
        }
        attached = ok;
    }

    @Override public void surfaceDestroyed(SurfaceHolder holder) {
        attached = false;
        Choreographer.getInstance().removeFrameCallback(this);
        detach();
    }

    @Override public void doFrame(long now) {
        if (!attached) return;
        /* 0 stands for 1/60 s, so the time in the background does not count. */
        int rc = step(lastFrame == 0 ? 0f : (now - lastFrame) * 1e-9f);
        lastFrame = now;
        if (rc < 0) {
            Log.e("Malphas", "Frame failed: " + rc);
            return;
        }
        Choreographer.getInstance().postFrameCallback(this);
    }

    @Override public boolean onTouchEvent(MotionEvent e) {
        int index = e.getActionIndex(), id = e.getPointerId(index);
        switch (e.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
            case MotionEvent.ACTION_POINTER_DOWN: touch(0, id, e.getX(index), e.getY(index)); break;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_POINTER_UP:   touch(1, id, e.getX(index), e.getY(index)); break;
            case MotionEvent.ACTION_CANCEL:       touch(3, id, e.getX(index), e.getY(index)); break;
            case MotionEvent.ACTION_MOVE:
                for (int i = 0; i < e.getPointerCount(); ++i) touch(2, e.getPointerId(i), e.getX(i), e.getY(i));
                break;
        }
        return true;
    }

    @Override protected void onDestroy() {
        super.onDestroy();
        destroy();
    }
}
```

In the manifest, keep the activity through a rotation. Otherwise Android destroys it, and `onDestroy` ends the game.

```xml
<activity
    android:name=".GameActivity"
    android:configChanges="orientation|screenSize|smallestScreenSize|screenLayout|keyboardHidden|uiMode|density"
    android:exported="true">
    <intent-filter>
        <action android:name="android.intent.action.MAIN" />
        <category android:name="android.intent.category.LAUNCHER" />
    </intent-filter>
</activity>
```

Home destroys the window but not the activity, so the game stops and goes on where it was. Android can still end the process while the app is in the background: save what the player cannot lose. The audio device stays open and is silent once the mixed sound runs out, because only a step mixes more.

## When it does not start

```bash
adb logcat -s Malphas
```

An app created with a window sends its `stderr` there too, so the messages of the renderer and the core appear with the tag `Malphas`. Without a window `stderr` stays as it is, which suits a test program run from `adb shell`.

| Message | What to check |
| --- | --- |
| `No core: malphas_init, ... is missing` | The library was linked without `malphas_core_android.o`. Build the core and configure CMake again. |
| `cannot open shader`, then `renderer creation returned -18` | The path in `shader_dir`, and that `assets/shaders/` was unpacked. |
| `Vulkan probe returned` a negative number | The device has no usable Vulkan driver. |
| `renderer creation returned -7` | The GPU lacks a feature the renderer needs. |
| `Cannot attach the window: error -5` | Another Vulkan surface or a canvas still uses this window. |
