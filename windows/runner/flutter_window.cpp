#include "flutter_window.h"

#include <windows.h>
#include <mfapi.h>
#include <mfplay.h>
#include <mmsystem.h>
#include <shobjidl.h>

#include <cstdint>
#include <cstring>
#include <cwchar>
#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "utils.h"

#define STB_VORBIS_HEADER_ONLY
#include "stb_vorbis.c"

#pragma warning(disable : 4995)

namespace {

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return std::wstring();
  int count = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                                  static_cast<int>(utf8.size()), nullptr, 0);
  if (count <= 0) return std::wstring();
  std::wstring wide(count, 0);
  MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()),
                      &wide[0], count);
  return wide;
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return std::string();
  int count = WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                                  static_cast<int>(wide.size()), nullptr, 0,
                                  nullptr, nullptr);
  if (count <= 0) return std::string();
  std::string utf8(count, 0);
  WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()),
                      &utf8[0], count, nullptr, nullptr);
  return utf8;
}

bool HasOggExtension(const std::wstring& path) {
  if (path.size() < 4) return false;
  return CompareStringOrdinal(path.c_str() + path.size() - 4, 4, L".ogg", 4,
                              TRUE) == CSTR_EQUAL;
}

uint64_t Fnv1a64(const std::wstring& s) {
  uint64_t hash = 14695981039346656037ULL;
  for (wchar_t ch : s) {
    hash ^= static_cast<uint64_t>(ch);
    hash *= 1099511628211ULL;
  }
  return hash;
}

std::wstring DecodeOggToTempWav(const std::wstring& ogg_path) {
  wchar_t temp_dir[MAX_PATH] = {0};
  DWORD temp_len = GetTempPathW(MAX_PATH, temp_dir);
  if (temp_len == 0 || temp_len >= MAX_PATH) return std::wstring();

  wchar_t hex_buf[64] = {0};
  swprintf_s(hex_buf, _countof(hex_buf), L"auramusic_ogg_%016llx.wav",
             static_cast<unsigned long long>(Fnv1a64(ogg_path)));
  std::wstring wav_path = std::wstring(temp_dir) + hex_buf;

  // Reuse already-decoded temp WAV if present and non-empty.
  WIN32_FILE_ATTRIBUTE_DATA attr = {};
  if (GetFileAttributesExW(wav_path.c_str(), GetFileExInfoStandard, &attr) &&
      (attr.nFileSizeHigh > 0 || attr.nFileSizeLow > 44)) {
    return wav_path;
  }

  HANDLE in_file = CreateFileW(ogg_path.c_str(), GENERIC_READ, FILE_SHARE_READ,
                               nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL,
                               nullptr);
  if (in_file == INVALID_HANDLE_VALUE) return std::wstring();

  LARGE_INTEGER file_size_li = {};
  if (!GetFileSizeEx(in_file, &file_size_li) || file_size_li.QuadPart <= 0 ||
      file_size_li.QuadPart > 256LL * 1024LL * 1024LL) {
    CloseHandle(in_file);
    return std::wstring();
  }

  std::vector<uint8_t> ogg_bytes(static_cast<size_t>(file_size_li.QuadPart));
  DWORD total_read = 0;
  while (total_read < ogg_bytes.size()) {
    DWORD chunk = 0;
    if (!ReadFile(in_file, ogg_bytes.data() + total_read,
                  static_cast<DWORD>(ogg_bytes.size() - total_read), &chunk,
                  nullptr) ||
        chunk == 0) {
      break;
    }
    total_read += chunk;
  }
  CloseHandle(in_file);
  if (total_read != ogg_bytes.size()) return std::wstring();

  int vorbis_err = 0;
  stb_vorbis* vorbis = stb_vorbis_open_memory(
      ogg_bytes.data(), static_cast<int>(ogg_bytes.size()), &vorbis_err,
      nullptr);
  if (!vorbis) return std::wstring();

  stb_vorbis_info info = stb_vorbis_get_info(vorbis);
  if (info.channels <= 0 || info.sample_rate == 0) {
    stb_vorbis_close(vorbis);
    return std::wstring();
  }

  HANDLE out_file = CreateFileW(wav_path.c_str(), GENERIC_WRITE, 0, nullptr,
                                CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (out_file == INVALID_HANDLE_VALUE) {
    stb_vorbis_close(vorbis);
    return std::wstring();
  }

  uint8_t wav_header[44] = {0};
  DWORD written = 0;
  WriteFile(out_file, wav_header, sizeof(wav_header), &written, nullptr);

  const int frames_per_chunk = 4096;
  std::vector<short> pcm_buf(static_cast<size_t>(frames_per_chunk) *
                             static_cast<size_t>(info.channels));
  uint32_t total_data_bytes = 0;

  while (true) {
    int frames = stb_vorbis_get_samples_short_interleaved(
        vorbis, info.channels, pcm_buf.data(), static_cast<int>(pcm_buf.size()));
    if (frames <= 0) break;
    DWORD bytes_to_write =
        static_cast<DWORD>(frames * info.channels * sizeof(short));
    DWORD bytes_written = 0;
    if (!WriteFile(out_file, pcm_buf.data(), bytes_to_write, &bytes_written,
                   nullptr) ||
        bytes_written != bytes_to_write) {
      CloseHandle(out_file);
      DeleteFileW(wav_path.c_str());
      stb_vorbis_close(vorbis);
      return std::wstring();
    }
    total_data_bytes += bytes_written;
  }

  stb_vorbis_close(vorbis);
  if (total_data_bytes == 0) {
    CloseHandle(out_file);
    DeleteFileW(wav_path.c_str());
    return std::wstring();
  }

  const uint16_t channels = static_cast<uint16_t>(info.channels);
  const uint32_t sample_rate = info.sample_rate;
  const uint16_t bits_per_sample = 16;
  const uint16_t block_align = channels * (bits_per_sample / 8);
  const uint32_t byte_rate = sample_rate * block_align;
  const uint32_t riff_size = 36 + total_data_bytes;

  auto put_u16 = [](uint8_t* p, uint16_t v) {
    p[0] = static_cast<uint8_t>(v & 0xFF);
    p[1] = static_cast<uint8_t>((v >> 8) & 0xFF);
  };
  auto put_u32 = [](uint8_t* p, uint32_t v) {
    p[0] = static_cast<uint8_t>(v & 0xFF);
    p[1] = static_cast<uint8_t>((v >> 8) & 0xFF);
    p[2] = static_cast<uint8_t>((v >> 16) & 0xFF);
    p[3] = static_cast<uint8_t>((v >> 24) & 0xFF);
  };

  memcpy(wav_header, "RIFF", 4);
  put_u32(wav_header + 4, riff_size);
  memcpy(wav_header + 8, "WAVE", 4);
  memcpy(wav_header + 12, "fmt ", 4);
  put_u32(wav_header + 16, 16);
  put_u16(wav_header + 20, 1);  // PCM
  put_u16(wav_header + 22, channels);
  put_u32(wav_header + 24, sample_rate);
  put_u32(wav_header + 28, byte_rate);
  put_u16(wav_header + 32, block_align);
  put_u16(wav_header + 34, bits_per_sample);
  memcpy(wav_header + 36, "data", 4);
  put_u32(wav_header + 40, total_data_bytes);

  LARGE_INTEGER zero = {};
  SetFilePointerEx(out_file, zero, nullptr, FILE_BEGIN);
  WriteFile(out_file, wav_header, sizeof(wav_header), &written, nullptr);
  CloseHandle(out_file);

  return wav_path;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {
  ReleaseMediaPlayer();
}

void FlutterWindow::ReleaseMediaPlayer() {
  if (mfp_player_ != nullptr) {
    mfp_player_->Stop();
    mfp_player_->Shutdown();
    mfp_player_->Release();
    mfp_player_ = nullptr;
  }
  current_opened_path_.clear();
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  MFStartup(MF_VERSION);

  RECT frame = GetClientArea();

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  RegisterAuraMusicChannel();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::RegisterAuraMusicChannel() {
  aura_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.auramusic/native_bridge",
          &flutter::StandardMethodCodec::GetInstance());

  aura_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const std::string& method = call.method_name();

        if (method == "play") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (!args) {
            result->Error("INVALID_ARGS", "Expected map arguments");
            return;
          }
          std::string path_utf8;
          int pos_ms = 0;
          double volume = 0.85;
          double speed = 1.0;

          auto path_it = args->find(flutter::EncodableValue("path"));
          if (path_it != args->end() &&
              std::holds_alternative<std::string>(path_it->second)) {
            path_utf8 = std::get<std::string>(path_it->second);
          }
          auto pos_it = args->find(flutter::EncodableValue("positionMs"));
          if (pos_it != args->end() &&
              std::holds_alternative<int32_t>(pos_it->second)) {
            pos_ms = std::get<int32_t>(pos_it->second);
          }
          auto vol_it = args->find(flutter::EncodableValue("volume"));
          if (vol_it != args->end() &&
              std::holds_alternative<double>(vol_it->second)) {
            volume = std::get<double>(vol_it->second);
          }
          auto spd_it = args->find(flutter::EncodableValue("speed"));
          if (spd_it != args->end() &&
              std::holds_alternative<double>(spd_it->second)) {
            speed = std::get<double>(spd_it->second);
          }

          std::wstring wide_path = Utf8ToWide(path_utf8);
          bool opened_ok = true;
          bool newly_created = false;

          if (wide_path != current_opened_path_ || mfp_player_ == nullptr) {
            ReleaseMediaPlayer();
            std::wstring media_path = wide_path;
            if (HasOggExtension(wide_path)) {
              std::wstring decoded_wav = DecodeOggToTempWav(wide_path);
              if (!decoded_wav.empty()) {
                media_path = decoded_wav;
              }
            }
            // Create Windows Media Foundation player with hWnd = nullptr (audio-only mode
            // for .mp4 video/audio containers, zero video rendering overhead, async workqueue!)
            // fStartPlayback = TRUE automatically starts playback when async media load finishes.
            HRESULT hr = MFPCreateMediaPlayer(
                media_path.c_str(), TRUE, MFP_OPTION_NONE, nullptr, nullptr,
                &mfp_player_);
            if (SUCCEEDED(hr) && mfp_player_ != nullptr) {
              current_opened_path_ = wide_path;
              newly_created = true;
            } else {
              opened_ok = false;
            }
          }

          int duration_ms = 0;
          if (mfp_player_ != nullptr) {
            float vol_f = static_cast<float>(volume);
            if (vol_f < 0.0f) vol_f = 0.0f;
            if (vol_f > 1.0f) vol_f = 1.0f;
            mfp_player_->SetVolume(vol_f);

            if (!newly_created) {
              float rate_f = static_cast<float>(speed);
              if (rate_f >= 0.5f && rate_f <= 2.0f) {
                mfp_player_->SetRate(rate_f);
              }
              PROPVARIANT pos_var;
              PropVariantInit(&pos_var);
              pos_var.vt = VT_I8;
              pos_var.hVal.QuadPart = static_cast<LONGLONG>(pos_ms) * 10000LL;
              mfp_player_->SetPosition(MFP_POSITIONTYPE_100NS, &pos_var);
              PropVariantClear(&pos_var);
              mfp_player_->Play();
            }

            PROPVARIANT dur_var;
            PropVariantInit(&dur_var);
            if (SUCCEEDED(
                    mfp_player_->GetDuration(MFP_POSITIONTYPE_100NS, &dur_var))) {
              if (dur_var.vt == VT_I8 || dur_var.vt == VT_UI8) {
                duration_ms =
                    static_cast<int>(dur_var.hVal.QuadPart / 10000LL);
              }
            }
            PropVariantClear(&dur_var);
          }

          flutter::EncodableMap res;
          res[flutter::EncodableValue("durationMs")] =
              flutter::EncodableValue(duration_ms);
          res[flutter::EncodableValue("ok")] =
              flutter::EncodableValue(opened_ok);
          result->Success(flutter::EncodableValue(res));
          return;
        }

        if (method == "pause") {
          if (mfp_player_ != nullptr) {
            mfp_player_->Pause();
          }
          result->Success();
          return;
        }

        if (method == "stop") {
          ReleaseMediaPlayer();
          result->Success();
          return;
        }

        if (method == "seek") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          int pos_ms = 0;
          if (args) {
            auto it = args->find(flutter::EncodableValue("positionMs"));
            if (it != args->end() &&
                std::holds_alternative<int32_t>(it->second)) {
              pos_ms = std::get<int32_t>(it->second);
            }
          }
          if (mfp_player_ != nullptr) {
            PROPVARIANT pos_var;
            PropVariantInit(&pos_var);
            pos_var.vt = VT_I8;
            pos_var.hVal.QuadPart = static_cast<LONGLONG>(pos_ms) * 10000LL;
            mfp_player_->SetPosition(MFP_POSITIONTYPE_100NS, &pos_var);
            PropVariantClear(&pos_var);
          }
          result->Success();
          return;
        }

        if (method == "setVolume") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          double volume = 0.85;
          if (args) {
            auto it = args->find(flutter::EncodableValue("volume"));
            if (it != args->end() &&
                std::holds_alternative<double>(it->second)) {
              volume = std::get<double>(it->second);
            }
          }
          if (mfp_player_ != nullptr) {
            float vol_f = static_cast<float>(volume);
            if (vol_f < 0.0f) vol_f = 0.0f;
            if (vol_f > 1.0f) vol_f = 1.0f;
            mfp_player_->SetVolume(vol_f);
          }
          result->Success();
          return;
        }

        if (method == "setSpeed") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          double speed = 1.0;
          if (args) {
            auto it = args->find(flutter::EncodableValue("speed"));
            if (it != args->end() &&
                std::holds_alternative<double>(it->second)) {
              speed = std::get<double>(it->second);
            }
          }
          if (mfp_player_ != nullptr) {
            mfp_player_->SetRate(static_cast<float>(speed));
          }
          result->Success();
          return;
        }

        if (method == "getPosition") {
          int pos_ms = -1;
          int len_ms = -1;
          if (mfp_player_ != nullptr) {
            PROPVARIANT pos_var;
            PropVariantInit(&pos_var);
            if (SUCCEEDED(
                    mfp_player_->GetPosition(MFP_POSITIONTYPE_100NS, &pos_var))) {
              if (pos_var.vt == VT_I8 || pos_var.vt == VT_UI8) {
                pos_ms = static_cast<int>(pos_var.hVal.QuadPart / 10000LL);
              }
            }
            PropVariantClear(&pos_var);

            PROPVARIANT dur_var;
            PropVariantInit(&dur_var);
            if (SUCCEEDED(
                    mfp_player_->GetDuration(MFP_POSITIONTYPE_100NS, &dur_var))) {
              if (dur_var.vt == VT_I8 || dur_var.vt == VT_UI8) {
                len_ms = static_cast<int>(dur_var.hVal.QuadPart / 10000LL);
              }
            }
            PropVariantClear(&dur_var);
          }
          flutter::EncodableMap res;
          res[flutter::EncodableValue("positionMs")] =
              flutter::EncodableValue(pos_ms);
          res[flutter::EncodableValue("durationMs")] =
              flutter::EncodableValue(len_ms);
          result->Success(flutter::EncodableValue(res));
          return;
        }

        if (method == "pickFolder") {
          IFileOpenDialog* pfd = nullptr;
          std::string selected;
          if (SUCCEEDED(CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                         CLSCTX_INPROC_SERVER,
                                         IID_PPV_ARGS(&pfd)))) {
            DWORD options = 0;
            if (SUCCEEDED(pfd->GetOptions(&options))) {
              pfd->SetOptions(options | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM);
            }
            if (SUCCEEDED(pfd->Show(GetHandle()))) {
              IShellItem* psi = nullptr;
              if (SUCCEEDED(pfd->GetResult(&psi))) {
                PWSTR pszPath = nullptr;
                if (SUCCEEDED(
                        psi->GetDisplayName(SIGDN_FILESYSPATH, &pszPath))) {
                  selected = WideToUtf8(pszPath);
                  CoTaskMemFree(pszPath);
                }
                psi->Release();
              }
            }
            pfd->Release();
          }
          if (selected.empty()) {
            result->Success();
          } else {
            result->Success(flutter::EncodableValue(selected));
          }
          return;
        }

        if (method == "pickAudioFiles") {
          IFileOpenDialog* pfd = nullptr;
          flutter::EncodableList files;
          if (SUCCEEDED(CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                         CLSCTX_INPROC_SERVER,
                                         IID_PPV_ARGS(&pfd)))) {
            COMDLG_FILTERSPEC rgSpec[] = {
                {L"Audio & MP4 Files (*.mp3;*.mp4;*.flac;*.wav;*.m4a;*.aac;*.ogg;*.wma)",
                 L"*.mp3;*.mp4;*.flac;*.wav;*.m4a;*.aac;*.ogg;*.wma"},
                {L"All Files (*.*)", L"*.*"},
            };
            pfd->SetFileTypes(ARRAYSIZE(rgSpec), rgSpec);
            DWORD options = 0;
            if (SUCCEEDED(pfd->GetOptions(&options))) {
              pfd->SetOptions(options | FOS_ALLOWMULTISELECT |
                              FOS_FORCEFILESYSTEM);
            }
            if (SUCCEEDED(pfd->Show(GetHandle()))) {
              IShellItemArray* psia = nullptr;
              if (SUCCEEDED(pfd->GetResults(&psia))) {
                DWORD count = 0;
                psia->GetCount(&count);
                for (DWORD i = 0; i < count; ++i) {
                  IShellItem* psi = nullptr;
                  if (SUCCEEDED(psia->GetItemAt(i, &psi))) {
                    PWSTR pszPath = nullptr;
                    if (SUCCEEDED(psi->GetDisplayName(SIGDN_FILESYSPATH,
                                                      &pszPath))) {
                      files.push_back(
                          flutter::EncodableValue(WideToUtf8(pszPath)));
                      CoTaskMemFree(pszPath);
                    }
                    psi->Release();
                  }
                }
                psia->Release();
              }
            }
            pfd->Release();
          }
          result->Success(flutter::EncodableValue(files));
          return;
        }

        result->NotImplemented();
      });
}

void FlutterWindow::OnDestroy() {
  ReleaseMediaPlayer();
  MFShutdown();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
