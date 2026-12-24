// Copy to secrets.h (excluded from git) and fill in.
#pragma once
#define WIFI_SSID ""     // a 2.4 GHz network; a "<name>_5G" SSID falls back to "<name>"
#define WIFI_PASS ""
#define BRIDGE_URL "http://<mac LAN IP>:7353"
// No bridge token here: the knob signs Wi-Fi requests with its own key, enrolled over BLE (device_key.cpp).
