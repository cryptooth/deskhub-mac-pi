# Desk Hub: Raspberry Pi ekranı + macOS companion

Bu çatal, [zacharyinserra/deskhub](https://github.com/zacharyinserra/deskhub) projesini
ESP32 kartı yerine **Raspberry Pi + dokunmatik ekran** ile, Windows yerine **macOS** ile
çalışacak hale getirir. ESP32 sürümü de aynen çalışmaya devam eder.

```
 Mac (companion, Python)  ──web soket (ws://deskhub.local/ws)──▶  Raspberry Pi (deskhub-hub, C + LVGL)
 CPU/GPU/RAM, Şu an çalan,                                          7" ekrana doğrudan çizer
 takvim, Claude kullanımı,                                          (masaüstü yok), dokunmatik,
 kısayollar, yazıcılar…                                             hava durumu kendisi çeker
```

## Nasıl çalışıyor

- `hub/` ESP32 firmware'inin ekranlarını (`firmware/main/ui*.c`) **hiç değiştirmeden** Linux ve
  macOS'ta derler. Altında küçük bir ESP-IDF uyumluluk katmanı var (`hub/compat/`):
  FreeRTOS → pthread, NVS → dosya, `esp_http_server` → kendi HTTP/web soket sunucusu,
  `esp_http_client` → libcurl.
- Ekran sürücüleri: **fbdev** (Pi, `/dev/fb0` + evdev dokunmatik + `/sys/class/backlight`),
  **sdl** (Mac'te pencere, fare = parmak), **headless** (ekransız; `/screenshot` ile bakılır).
- Ayarlar derleme yerine çalışma anında `/etc/deskhub/hub.conf` dosyasından gelir
  (şehir, birimler, saat, döndürme, token).
- Companion macOS'ta: Şu an çalan (her uygulama, `media-control` ile; yoksa Music ve Spotify),
  ekran uykusu, ses/mikrofon kapatma, kısayollar (`open`, ses, kilit), Apple GPU yükü,
  Claude bekleme uyarısında ilgili uygulamayı öne getirme, girişte başlatma (LaunchAgent).

## 1. Raspberry Pi (Pi 3B, Raspberry Pi OS Lite 64-bit, resmi 7" ekran)

Pi'de, SSH ile:

```sh
sudo apt-get install -y git
git clone <bu repo> ~/deskhub
sudo ~/deskhub/hub/scripts/install-pi.sh
```

Betik paketleri kurar, `deskhub-hub`'ı derler (Pi 3'te ilk derleme 5-15 dk), şehir/birim/saat
sorar, servisi kurar ve sonunda **adresi ve token'ı** yazar. Bir kere `sudo reboot`.

| İş | Komut |
| --- | --- |
| Ayarları değiştir | `sudo deskhub-hub-config` |
| Güncelle | `sudo deskhub-hub-update` |
| Log | `journalctl -u deskhub-hub -f` |
| Ekran ters | `hub.conf` → `rotate = 180` |
| Daireler basık/yayvan | `hub.conf` → `pixel_aspect = 1.074` (7" ekran; varsayılan `auto`, ekranın mm ölçüsünden) |
| Dokunmatik ters/yanlış eksen | `touch_invert_x`, `touch_invert_y`, `touch_swap_xy` |

Touch Display 2 (720×1280) gibi farklı bir ekranda 800×480 arayüz döndürülüp sığacak
şekilde ölçeklenir (`rotate = 90` veya `270`).

## 2. Mac (companion)

```sh
brew install uv
brew tap ungive/media-control && brew install media-control   # Şu an çalan için
cd deskhub/companion
uv run deskhub-setup      # "Hub" sorusuna: pi  → adres: deskhub.local, token: Pi'nin yazdığı
uv run python -m deskhub
```

Kurulumun son adımı companion'ı girişte gizli başlatır (`~/Library/LaunchAgents/com.deskhub.companion.plist`,
log: `~/.deskhub/companion.log`). Kapatmak için `uv run deskhub-startup --remove`.

İzinler: kısayollardaki tuş kombinasyonları ve "kilitle" için Sistem Ayarları → Gizlilik ve
Güvenlik → **Erişilebilirlik**'te Terminal'e (veya Python'a) izin verin.

## Pi olmadan Mac'te denemek

```sh
brew install cmake sdl2
hub/scripts/run-mac.sh            # 800×480 pencere açılır, token'ı yazar
```

`companion/config.toml` içinde `[hub] host = "localhost:8080"` ve aynı token.

## macOS'ta henüz olmayanlar

- Menü çubuğu simgesi (Windows'taki tepsi simgesi). Ayarlar sayfası tarayıcıdan açılır: `uv run deskhub-config`.
- Steam oyunları sayfası (Windows kayıt defterine bakıyor).
- GPU sıcaklığı ve VRAM (Apple Silicon'da ayrı VRAM yok; GPU yükü gösteriliyor).

## Menü çubuğu uygulaması (DeskHub.app)

`macos-app/` içinde, companion'ı senin yerine çalıştıran bir Swift menü çubuğu uygulaması var:
bağlantı durumu, ekranın canlı görüntüsü (tıklayınca ekrana dokunur), ekran adresi/token
ayarı, oturum açılışında başlatma ve kayıt penceresi.

```sh
cd macos-app
scripts/build-app.sh --install   # ~/Applications/DeskHub.app olarak kurar ve açar
```
