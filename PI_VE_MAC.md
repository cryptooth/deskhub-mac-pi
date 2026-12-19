# Desk Hub: Raspberry Pi ekranı + macOS companion

Bu çatal, [zacharyinserra/deskhub](https://github.com/zacharyinserra/deskhub) projesini
ESP32 kartı yerine **Raspberry Pi + dokunmatik ekran** ile, Windows yerine **macOS** ile
çalışacak hale getirir. ESP32 sürümü de aynen çalışmaya devam eder.

```
 Mac (DeskHub.app, Swift) ──web soket (ws://deskhub.local/ws)──▶  Raspberry Pi (deskhub-hub, C + LVGL)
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
- DeskHub.app macOS'ta: Şu an çalan (her uygulama, `media-control` ile; yoksa Music ve Spotify),
  ekran uykusu, ses/mikrofon kapatma, kısayollar (`open`, ses, kilit), Apple GPU yükü,
  Claude bekleme uyarısında ilgili uygulamayı öne getirme, girişte başlatma.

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

## 2. Mac (DeskHub.app)

Mac tarafı tamamen Swift ile yazılmış bir menü çubuğu uygulamasıdır; Python veya `uv` gerekmez.

```sh
brew tap ungive/media-control && brew install media-control   # Şu an çalan için (yoksa Music ve Spotify)
cd deskhub/macos-app
scripts/build-app.sh --install    # /Applications/DeskHub.app olarak kurar ve açar
```

Menüdeki **Ayarlar…**: ekran türü (Raspberry Pi), adres (`deskhub.local`) ve Pi'nin yazdığı token.
**Widget ve sayfa ayarları…** tarayıcıda ayar sayfasını açar (sayfalar, Home, kısayollar, takvimler,
yazıcılar, oyunlar, AI, internet, GitHub). Ayarlar `companion/config.toml`'da durur; şifreler,
token'lar ve yazıcı erişim kodları macOS Anahtar Zinciri'nde.

İzinler (ilk kullanımda macOS sorar):
- **Takvimler**: ekranın takvimi Takvim uygulamasındaki tüm hesaplardan gelir.
- **Anahtar Zinciri**: GitHub token'ı, yazıcı erişim kodu, iCloud uygulama şifresi için "Her Zaman İzin Ver".
- **Erişilebilirlik**: kısayollardaki tuş kombinasyonları için (Sistem Ayarları → Gizlilik ve Güvenlik).

Claude Code uyarıları için kancalar `~/.claude/settings.json`'a ayar sayfasından eklenir
(AI → "Install hooks"); `DeskHub.app/Contents/MacOS/deskhub-hook` çalıştırırlar.

## Pi olmadan Mac'te denemek

```sh
brew install cmake sdl2
hub/scripts/run-mac.sh            # 800×480 pencere açılır, token'ı yazar
```

DeskHub.app ayarlarında adres `localhost:8080` ve aynı token.

## macOS'ta olmayanlar

- Steam kütüphanesi (Windows kayıt defterine bakıyor). Oyunlar sayfası config.toml'daki `[[games]]` oyunlarını gösterir.
- Bambu Lab dışındaki yazıcılar (Klipper, Prusa, OctoPrint…) ve Bambu bulut girişi (e-posta kodu soruyor).
  Bambu LAN (IP, seri no, erişim kodu) çalışır.
- Plex / Jellyfin sunucuları.
- GPU sıcaklığı ve VRAM (Apple Silicon'da ayrı VRAM yok; GPU yükü ve Disk kartı gösteriliyor).

## DeskHub.app'ın içi

`macos-app/` (ayrıntılar: [macos-app/README.md](macos-app/README.md)): menü çubuğunda bağlantı
durumu, ekranın canlı görüntüsü (tıklayınca ekrana dokunur), ekran adresi/token ayarı, oturum
açılışında başlatma ve kayıt penceresi; arkada ekrana giden her şey (istatistik, takvim, çalan
müzik, kısayollar, AI limitleri, yazıcı, internet, GitHub, oyunlar) ve ayar sayfası.

## Kasa (3D baskı)

Resmi 7" ekran + Pi 3 A+ için 25° yatık tek gövde kama kasa: `~/Documents/Projeler/CLAUDE/3D-Tasarim/tasarimlar/deskhub-pi-kasa` (build.py, baski/*.stl, NOTLAR.md).
