# Running Gemma 4 on Mobile & Connecting to Maakloei

You can offload local inference (such as **Gemma 4**) to an Android phone and connect it to the **Maakloei** macOS coding agent over USB using `adb` port forwarding.

## Step-by-Step Guide

### 1. Clone Edge Gallery & Add a Local OpenAI Server
Ask your AI coding assistant to clone the open-source [Google AI Edge Gallery](https://github.com/google-ai-edge/gallery) repository and inject a lightweight local **OpenAI-compatible HTTP server** (e.g., `/v1/chat/completions`, `/v1/models`) backed by the app's local on-device models (such as Gemma 4).

### 2. Build & Install the APK on Your Mobile Device
Build the modified Android project and install the resulting `.apk` onto your Android phone (via Android Studio or `adb install`).

### 3. Start the Local Server on Mobile
Open the installed app on your phone, select/download **Gemma 4**, and start the local OpenAI-compatible server. Note the port it listens on (for example, `8081`).

### 4. Connect Your Phone via USB Debugging
1. Enable **Developer Options** and **USB Debugging** on your Android device.
2. Connect the phone to your Mac with a USB cable and accept the RSA debugging prompt on the phone.

### 5. Forward the Port via `adb`
Go to your Android SDK `platform-tools` directory and forward the mobile server port to your Mac:

```bash
cd /path/to/platform-tools
./adb forward tcp:8081 tcp:8081
```

*(Replace `8081` with whatever port your mobile OpenAI server is listening on.)*

### 6. Configure & Start the Proxy in the Maakloei macOS App
1. Open the **Maakloei** macOS app.
2. Start the proxy and configure the **upstream host** to `localhost` (or `127.0.0.1`, since the mobile port is forwarded locally via `adb`) and set the **upstream port** to your mobile server port (e.g., `8081`).

### 7. Start Coding — With Tools!
You're ready to go. Select your workspace in Maakloei and start coding with full local tool-calling support powered by Gemma 4 running on your phone!
