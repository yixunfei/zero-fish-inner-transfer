#include "conversation_tools.h"

#include <shellapi.h>
#include <wincodec.h>
#include <wrl/client.h>

namespace {

using Microsoft::WRL::ComPtr;
constexpr uint64_t kMaxPixels = 16 * 1024 * 1024;
constexpr uint64_t kMaxPngBytes = 24 * 1024 * 1024;

bool Launch(HWND owner, const wchar_t* target) {
  SHELLEXECUTEINFOW request{};
  request.cbSize = sizeof(request);
  request.fMask = SEE_MASK_FLAG_NO_UI;
  request.hwnd = owner;
  request.lpVerb = L"open";
  request.lpFile = target;
  request.nShow = SW_SHOWNORMAL;
  return ShellExecuteExW(&request) != FALSE;
}

class Clipboard {
 public:
  explicit Clipboard(HWND owner) : open_(OpenClipboard(owner) != FALSE) {}
  ~Clipboard() {
    if (open_) CloseClipboard();
  }
  bool open() const { return open_; }

 private:
  const bool open_;
};

std::optional<std::vector<uint8_t>> EncodePng(HBITMAP handle) {
  BITMAP size{};
  if (!GetObjectW(handle, sizeof(size), &size) || size.bmWidth <= 0 ||
      size.bmHeight <= 0 ||
      static_cast<uint64_t>(size.bmWidth) * size.bmHeight > kMaxPixels) {
    return std::nullopt;
  }
  ComPtr<IWICImagingFactory> factory;
  ComPtr<IWICBitmap> bitmap;
  ComPtr<IStream> stream;
  ComPtr<IWICBitmapEncoder> encoder;
  ComPtr<IWICBitmapFrameEncode> frame;
  if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(factory.GetAddressOf()))) ||
      FAILED(factory->CreateBitmapFromHBITMAP(handle, nullptr, WICBitmapIgnoreAlpha,
                                            bitmap.GetAddressOf())) ||
      FAILED(CreateStreamOnHGlobal(nullptr, TRUE, stream.GetAddressOf())) ||
      FAILED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr,
                                    encoder.GetAddressOf())) ||
      FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) ||
      FAILED(encoder->CreateNewFrame(frame.GetAddressOf(), nullptr)) ||
      FAILED(frame->Initialize(nullptr)) ||
      FAILED(frame->WriteSource(bitmap.Get(), nullptr)) ||
      FAILED(frame->Commit()) || FAILED(encoder->Commit())) {
    return std::nullopt;
  }
  STATSTG info{};
  if (FAILED(stream->Stat(&info, STATFLAG_NONAME)) ||
      info.cbSize.QuadPart == 0 || info.cbSize.QuadPart > kMaxPngBytes ||
      FAILED(stream->Seek({}, STREAM_SEEK_SET, nullptr))) {
    return std::nullopt;
  }
  std::vector<uint8_t> bytes(static_cast<size_t>(info.cbSize.QuadPart));
  ULONG actual = 0;
  if (FAILED(stream->Read(bytes.data(), static_cast<ULONG>(bytes.size()), &actual)) ||
      actual != bytes.size()) {
    return std::nullopt;
  }
  return bytes;
}

}  // namespace

bool LaunchEmail(HWND owner, const std::string& address) {
  if (address.compare(0, 7, "mailto:") != 0 || address.size() > 8000) {
    return false;
  }
  for (const unsigned char character : address) {
    if (character < 33 || character > 126) return false;
  }
  return Launch(owner, std::wstring(address.begin(), address.end()).c_str());
}

std::optional<DWORD> StartScreenshot(HWND owner) {
  const auto sequence = GetClipboardSequenceNumber();
  if (!Launch(owner, L"ms-screenclip://capture/image?rectangle&api-version=1.2&user-agent=ZeroFish") &&
      !Launch(owner, L"SnippingTool.exe")) {
    return std::nullopt;
  }
  return sequence;
}

std::optional<std::vector<uint8_t>> ReadClipboardImage(
    HWND owner, std::optional<DWORD> after) {
  const Clipboard clipboard(owner);
  if (!clipboard.open() || (after && GetClipboardSequenceNumber() == *after)) {
    return std::nullopt;
  }
  const auto image = static_cast<HBITMAP>(GetClipboardData(CF_BITMAP));
  return image ? EncodePng(image) : std::nullopt;
}
