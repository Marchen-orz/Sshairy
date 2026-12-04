#include "file_drag_out.h"

#include <flutter/standard_method_codec.h>
#include <ole2.h>
#include <shellapi.h>
#include <shldisp.h>
#include <shlobj.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <deque>
#include <mutex>
#include <utility>
#include <vector>

namespace {

std::wstring Utf16(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                                       static_cast<int>(utf8.size()), nullptr, 0);
  if (size <= 0) return {};
  std::wstring out(static_cast<size_t>(size), L'\0');
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                          static_cast<int>(utf8.size()), out.data(), size) != size) {
    return {};
  }
  return out;
}

FILETIME EpochMsToFileTime(int64_t ms) {
  constexpr uint64_t kEpochDiff100Ns = 116444736000000000ULL;
  const uint64_t clamped = ms > 0 ? static_cast<uint64_t>(ms) : 0ULL;
  const uint64_t ticks = clamped * 10000ULL + kEpochDiff100Ns;
  FILETIME ft = {};
  ft.dwLowDateTime = static_cast<DWORD>(ticks & 0xFFFFFFFFULL);
  ft.dwHighDateTime = static_cast<DWORD>(ticks >> 32);
  return ft;
}

bool SameFormatEtc(const FORMATETC& a, const FORMATETC& b) {
  return a.cfFormat == b.cfFormat && a.dwAspect == b.dwAspect && a.lindex == b.lindex &&
         (a.tymed & b.tymed) != 0;
}

HRESULT DuplicateHGlobal(HGLOBAL src, HGLOBAL* dst) {
  if (src == nullptr || dst == nullptr) return E_INVALIDARG;
  const SIZE_T size = GlobalSize(src);
  HGLOBAL copy = GlobalAlloc(GMEM_MOVEABLE, size);
  if (copy == nullptr) return E_OUTOFMEMORY;
  void* src_ptr = GlobalLock(src);
  void* dst_ptr = GlobalLock(copy);
  if (src_ptr == nullptr || dst_ptr == nullptr) {
    if (src_ptr != nullptr) GlobalUnlock(src);
    if (dst_ptr != nullptr) GlobalUnlock(copy);
    GlobalFree(copy);
    return E_FAIL;
  }
  if (size > 0) std::memcpy(dst_ptr, src_ptr, size);
  GlobalUnlock(src);
  GlobalUnlock(copy);
  *dst = copy;
  return S_OK;
}

HRESULT CopyStgMedium(const STGMEDIUM& src, STGMEDIUM* dst) {
  if (dst == nullptr) return E_POINTER;
  *dst = {};
  dst->tymed = src.tymed;
  dst->pUnkForRelease = nullptr;
  if (src.tymed == TYMED_HGLOBAL) {
    return DuplicateHGlobal(src.hGlobal, &dst->hGlobal);
  }
  if (src.tymed == TYMED_ISTREAM && src.pstm != nullptr) {
    src.pstm->AddRef();
    dst->pstm = src.pstm;
    return S_OK;
  }
  return DV_E_TYMED;
}

struct StoredFormat {
  FORMATETC format = {};
  STGMEDIUM medium = {};
};

class ExtraFormats {
 public:
  ~ExtraFormats() {
    for (auto& entry : entries_) {
      ReleaseStgMedium(&entry.medium);
    }
  }

  HRESULT Set(FORMATETC* pformatetc, STGMEDIUM* pmedium, BOOL fRelease) {
    if (pformatetc == nullptr || pmedium == nullptr) return E_INVALIDARG;
    if (pmedium->tymed != TYMED_HGLOBAL && pmedium->tymed != TYMED_ISTREAM) {
      return DV_E_TYMED;
    }
    STGMEDIUM owned = {};
    if (fRelease) {
      owned = *pmedium;
    } else {
      const HRESULT hr = CopyStgMedium(*pmedium, &owned);
      if (FAILED(hr)) return hr;
    }
    FORMATETC key = *pformatetc;
    key.ptd = nullptr;
    for (auto& entry : entries_) {
      if (SameFormatEtc(entry.format, key)) {
        ReleaseStgMedium(&entry.medium);
        entry.format = key;
        entry.medium = owned;
        return S_OK;
      }
    }
    entries_.push_back(StoredFormat{key, owned});
    return S_OK;
  }

  bool Has(const FORMATETC& query) const {
    for (const auto& entry : entries_) {
      if (SameFormatEtc(entry.format, query)) return true;
    }
    return false;
  }

  HRESULT Get(const FORMATETC& query, STGMEDIUM* out) const {
    for (const auto& entry : entries_) {
      if (SameFormatEtc(entry.format, query)) {
        return CopyStgMedium(entry.medium, out);
      }
    }
    return DV_E_FORMATETC;
  }

  void AppendTo(std::vector<FORMATETC>& out) const {
    for (const auto& entry : entries_) {
      out.push_back(entry.format);
    }
  }

 private:
  std::vector<StoredFormat> entries_;
};

// Detects when the user drags back into our own window so Dart can handle the drop as an in-app pane transfer.
class AppDropSource final : public IDropSource {
 public:
  AppDropSource(HWND owner_window, HWND content_window)
      : owner_window_(owner_window), content_window_(content_window) {}

  bool dropped_internal() const { return dropped_internal_; }
  POINT drop_client_point() const { return drop_client_point_; }

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
    if (ppv == nullptr) return E_POINTER;
    if (riid == IID_IUnknown || riid == IID_IDropSource) {
      *ppv = static_cast<IDropSource*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return static_cast<ULONG>(++refs_); }

  ULONG STDMETHODCALLTYPE Release() override {
    const LONG count = --refs_;
    if (count == 0) delete this;
    return static_cast<ULONG>(count);
  }

  HRESULT STDMETHODCALLTYPE QueryContinueDrag(BOOL fEscapePressed, DWORD grfKeyState) override {
    if (fEscapePressed) return DRAGDROP_S_CANCEL;
    if ((grfKeyState & MK_LBUTTON) == 0) {
      POINT pt = {};
      if (GetCursorPos(&pt)) {
        const HWND under = WindowFromPoint(pt);
        if (under != nullptr && (under == owner_window_ || IsChild(owner_window_, under))) {
          POINT client = pt;
          ScreenToClient(content_window_ != nullptr ? content_window_ : owner_window_, &client);
          dropped_internal_ = true;
          drop_client_point_ = client;
          return DRAGDROP_S_CANCEL;
        }
      }
      return DRAGDROP_S_DROP;
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE GiveFeedback(DWORD) override { return DRAGDROP_S_USEDEFAULTCURSORS; }

 private:
  ~AppDropSource() = default;

  std::atomic<LONG> refs_{1};
  HWND owner_window_ = nullptr;
  HWND content_window_ = nullptr;
  bool dropped_internal_ = false;
  POINT drop_client_point_ = {};
};

class LocalDataObject final : public IDataObject {
 public:
  explicit LocalDataObject(std::vector<std::wstring> paths) : paths_(std::move(paths)) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
    if (ppv == nullptr) return E_POINTER;
    if (riid == IID_IUnknown || riid == IID_IDataObject) {
      *ppv = static_cast<IDataObject*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return static_cast<ULONG>(++refs_); }

  ULONG STDMETHODCALLTYPE Release() override {
    const LONG count = --refs_;
    if (count == 0) delete this;
    return static_cast<ULONG>(count);
  }

  HRESULT STDMETHODCALLTYPE GetData(FORMATETC* pformatetcIn, STGMEDIUM* pmedium) override {
    if (pformatetcIn == nullptr || pmedium == nullptr) return E_INVALIDARG;
    *pmedium = {};
    if (pformatetcIn->cfFormat == CF_HDROP && pformatetcIn->dwAspect == DVASPECT_CONTENT &&
        (pformatetcIn->tymed & TYMED_HGLOBAL) != 0) {
      size_t chars = 1;  // final NUL
      for (const auto& path : paths_) {
        chars += path.size() + 1;
      }
      const SIZE_T bytes = sizeof(DROPFILES) + chars * sizeof(wchar_t);
      HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, bytes);
      if (mem == nullptr) return E_OUTOFMEMORY;
      auto* drop = static_cast<DROPFILES*>(GlobalLock(mem));
      if (drop == nullptr) {
        GlobalFree(mem);
        return E_FAIL;
      }
      drop->pFiles = sizeof(DROPFILES);
      drop->fWide = TRUE;
      wchar_t* cursor = reinterpret_cast<wchar_t*>(reinterpret_cast<uint8_t*>(drop) + sizeof(DROPFILES));
      for (const auto& path : paths_) {
        std::memcpy(cursor, path.c_str(), (path.size() + 1) * sizeof(wchar_t));
        cursor += path.size() + 1;
      }
      *cursor = L'\0';
      GlobalUnlock(mem);
      pmedium->tymed = TYMED_HGLOBAL;
      pmedium->hGlobal = mem;
      return S_OK;
    }
    return extras_.Get(*pformatetcIn, pmedium);
  }

  HRESULT STDMETHODCALLTYPE GetDataHere(FORMATETC*, STGMEDIUM*) override { return E_NOTIMPL; }

  HRESULT STDMETHODCALLTYPE QueryGetData(FORMATETC* pformatetc) override {
    if (pformatetc == nullptr) return E_INVALIDARG;
    if (pformatetc->cfFormat == CF_HDROP && pformatetc->dwAspect == DVASPECT_CONTENT &&
        (pformatetc->tymed & TYMED_HGLOBAL) != 0) {
      return S_OK;
    }
    return extras_.Has(*pformatetc) ? S_OK : DV_E_FORMATETC;
  }

  HRESULT STDMETHODCALLTYPE GetCanonicalFormatEtc(FORMATETC*, FORMATETC* pformatetcOut) override {
    if (pformatetcOut == nullptr) return E_POINTER;
    pformatetcOut->ptd = nullptr;
    return E_NOTIMPL;
  }

  HRESULT STDMETHODCALLTYPE SetData(FORMATETC* pformatetc, STGMEDIUM* pmedium, BOOL fRelease) override {
    return extras_.Set(pformatetc, pmedium, fRelease);
  }

  HRESULT STDMETHODCALLTYPE EnumFormatEtc(DWORD dwDirection, IEnumFORMATETC** ppenumFormatEtc) override {
    if (dwDirection != DATADIR_GET) return E_NOTIMPL;
    std::vector<FORMATETC> formats;
    formats.push_back(FORMATETC{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL});
    extras_.AppendTo(formats);
    return SHCreateStdEnumFmtEtc(static_cast<UINT>(formats.size()), formats.data(), ppenumFormatEtc);
  }

  HRESULT STDMETHODCALLTYPE DAdvise(FORMATETC*, DWORD, IAdviseSink*, DWORD*) override { return OLE_E_ADVISENOTSUPPORTED; }
  HRESULT STDMETHODCALLTYPE DUnadvise(DWORD) override { return OLE_E_ADVISENOTSUPPORTED; }
  HRESULT STDMETHODCALLTYPE EnumDAdvise(IEnumSTATDATA**) override { return OLE_E_ADVISENOTSUPPORTED; }

 private:
  ~LocalDataObject() = default;

  std::atomic<LONG> refs_{1};
  std::vector<std::wstring> paths_;
  ExtraFormats extras_;
};

struct VirtualItem {
  std::wstring relative_path;
  bool is_dir = false;
  bool has_size = false;
  uint64_t size = 0;
  bool has_modified = false;
  FILETIME modified = {};
};

enum class UiTaskKind {
  kOpenStream,
  kReadStream,
  kCloseStream,
  kEndSession,
};

struct UiTask {
  UiTaskKind kind = UiTaskKind::kEndSession;
  int64_t session_id = 0;
  int64_t stream_id = 0;
  int32_t index = 0;
  int32_t max_bytes = 0;
};

struct StreamPipe {
  StreamPipe() : event(CreateEventW(nullptr, TRUE, FALSE, nullptr)) {}
  ~StreamPipe() {
    if (event != nullptr) CloseHandle(event);
  }

  StreamPipe(const StreamPipe&) = delete;
  StreamPipe& operator=(const StreamPipe&) = delete;

  std::mutex mutex;
  HANDLE event = nullptr;
  std::vector<uint8_t> buffer;
  size_t offset = 0;
  bool read_in_flight = false;
  bool eof = false;
  bool failed = false;
  bool aborted = false;
};

}  // namespace

struct FileDragOut::UiBridge {
  explicit UiBridge(HWND window) : hwnd(window), ui_thread_id(GetCurrentThreadId()) {}

  void Post(UiTask task) {
    HWND target = nullptr;
    {
      std::lock_guard<std::mutex> lock(mutex);
      if (hwnd == nullptr) return;
      queue.push_back(task);
      target = hwnd;
    }
    PostMessageW(target, FileDragOut::kTaskMessage, 0, 0);
  }

  void Disable() {
    std::lock_guard<std::mutex> lock(mutex);
    hwnd = nullptr;
    queue.clear();
  }

  std::deque<UiTask> TakeAll() {
    std::lock_guard<std::mutex> lock(mutex);
    std::deque<UiTask> out;
    out.swap(queue);
    return out;
  }

  std::mutex mutex;
  HWND hwnd = nullptr;
  DWORD ui_thread_id = 0;
  std::deque<UiTask> queue;
};

struct FileDragOut::VirtualDragSession {
  VirtualDragSession(int64_t id, std::shared_ptr<UiBridge> ui_bridge)
      : session_id(id), bridge(std::move(ui_bridge)) {}

  std::shared_ptr<StreamPipe> CreateStream(int64_t* out_id) {
    std::lock_guard<std::mutex> lock(mutex);
    auto pipe = std::make_shared<StreamPipe>();
    if (aborted) {
      pipe->aborted = true;
      if (pipe->event != nullptr) SetEvent(pipe->event);
      *out_id = 0;
      return pipe;
    }
    const int64_t id = ++next_stream_id;
    streams[id] = pipe;
    *out_id = id;
    return pipe;
  }

  std::shared_ptr<StreamPipe> FindStream(int64_t stream_id) {
    std::lock_guard<std::mutex> lock(mutex);
    const auto it = streams.find(stream_id);
    return it == streams.end() ? nullptr : it->second;
  }

  void RemoveStream(int64_t stream_id) {
    std::lock_guard<std::mutex> lock(mutex);
    streams.erase(stream_id);
  }

  void AbortAll() {
    std::vector<std::shared_ptr<StreamPipe>> active;
    {
      std::lock_guard<std::mutex> lock(mutex);
      aborted = true;
      for (const auto& [id, pipe] : streams) {
        active.push_back(pipe);
      }
      streams.clear();
    }
    for (const auto& pipe : active) {
      std::lock_guard<std::mutex> lock(pipe->mutex);
      pipe->aborted = true;
      if (pipe->event != nullptr) SetEvent(pipe->event);
    }
  }

  const int64_t session_id;
  std::shared_ptr<UiBridge> bridge;
  std::mutex mutex;
  int64_t next_stream_id = 0;
  bool aborted = false;
  std::map<int64_t, std::shared_ptr<StreamPipe>> streams;
};

namespace {

class VirtualFileStream final : public IStream {
 public:
  VirtualFileStream(std::shared_ptr<FileDragOut::VirtualDragSession> session,
                    int32_t item_index,
                    VirtualItem item)
      : session_(std::move(session)), item_(std::move(item)) {
    pipe_ = session_->CreateStream(&stream_id_);
    if (stream_id_ != 0) {
      session_->bridge->Post(UiTask{UiTaskKind::kOpenStream, session_->session_id, stream_id_, item_index, 0});
    }
  }

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
    if (ppv == nullptr) return E_POINTER;
    if (riid == IID_IUnknown || riid == IID_ISequentialStream || riid == IID_IStream) {
      *ppv = static_cast<IStream*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return static_cast<ULONG>(++refs_); }

  ULONG STDMETHODCALLTYPE Release() override {
    const LONG count = --refs_;
    if (count == 0) delete this;
    return static_cast<ULONG>(count);
  }

  HRESULT STDMETHODCALLTYPE Read(void* pv, ULONG cb, ULONG* pcbRead) override {
    if (pcbRead != nullptr) *pcbRead = 0;
    if (pv == nullptr) return STG_E_INVALIDPOINTER;
    if (cb == 0) return S_OK;
    if (pipe_ == nullptr || pipe_->event == nullptr) return E_FAIL;

    auto* dst = static_cast<uint8_t*>(pv);
    ULONG copied = 0;
    while (copied < cb) {
      bool need_wait = false;
      {
        std::lock_guard<std::mutex> lock(pipe_->mutex);
        if (pipe_->offset < pipe_->buffer.size()) {
          const size_t avail = pipe_->buffer.size() - pipe_->offset;
          const size_t take = (std::min)(avail, static_cast<size_t>(cb - copied));
          std::memcpy(dst + copied, pipe_->buffer.data() + pipe_->offset, take);
          pipe_->offset += take;
          copied += static_cast<ULONG>(take);
          bytes_read_ += take;
          if (pipe_->offset >= pipe_->buffer.size()) {
            pipe_->buffer.clear();
            pipe_->offset = 0;
          }
          continue;
        }
        if (pipe_->aborted) return E_ABORT;
        if (pipe_->failed) return E_FAIL;
        if (pipe_->eof) break;
        if (!pipe_->read_in_flight) {
          pipe_->read_in_flight = true;
          ResetEvent(pipe_->event);
          const uint32_t want = (std::min)(
              (std::max)(static_cast<uint32_t>(cb - copied), 65536U), 262144U);
          session_->bridge->Post(UiTask{
              UiTaskKind::kReadStream, session_->session_id, stream_id_, 0, static_cast<int32_t>(want)});
        }
        need_wait = true;
      }

      if (need_wait) {
        if (GetCurrentThreadId() != session_->bridge->ui_thread_id) {
          const DWORD waited = WaitForSingleObject(pipe_->event, INFINITE);
          if (waited != WAIT_OBJECT_0) return E_FAIL;
        } else {
          // Synchronous drop target reading on the UI thread: pump messages so Dart can deliver chunks.
          const DWORD waited = MsgWaitForMultipleObjects(1, &pipe_->event, FALSE, INFINITE, QS_ALLINPUT);
          if (waited == WAIT_OBJECT_0 + 1) {
            MSG msg = {};
            while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
              if (msg.message == WM_QUIT) {
                PostQuitMessage(static_cast<int>(msg.wParam));
                return E_ABORT;
              }
              TranslateMessage(&msg);
              DispatchMessageW(&msg);
            }
          } else if (waited != WAIT_OBJECT_0) {
            return E_FAIL;
          }
        }
      }
    }

    if (pcbRead != nullptr) *pcbRead = copied;
    return copied == cb ? S_OK : S_FALSE;
  }

  HRESULT STDMETHODCALLTYPE Write(const void*, ULONG, ULONG*) override { return STG_E_ACCESSDENIED; }

  HRESULT STDMETHODCALLTYPE Seek(LARGE_INTEGER dlibMove, DWORD dwOrigin, ULARGE_INTEGER* plibNewPosition) override {
    if (dwOrigin == STREAM_SEEK_CUR && dlibMove.QuadPart == 0) {
      if (plibNewPosition != nullptr) plibNewPosition->QuadPart = bytes_read_;
      return S_OK;
    }
    if (dwOrigin == STREAM_SEEK_SET && dlibMove.QuadPart >= 0 &&
        static_cast<uint64_t>(dlibMove.QuadPart) == bytes_read_) {
      if (plibNewPosition != nullptr) plibNewPosition->QuadPart = bytes_read_;
      return S_OK;
    }
    if (dwOrigin == STREAM_SEEK_END && dlibMove.QuadPart == 0 && item_.has_size && bytes_read_ == item_.size) {
      if (plibNewPosition != nullptr) plibNewPosition->QuadPart = item_.size;
      return S_OK;
    }
    return STG_E_INVALIDFUNCTION;
  }

  HRESULT STDMETHODCALLTYPE SetSize(ULARGE_INTEGER) override { return E_NOTIMPL; }

  HRESULT STDMETHODCALLTYPE CopyTo(IStream* pstm, ULARGE_INTEGER cb, ULARGE_INTEGER* pcbRead,
                                   ULARGE_INTEGER* pcbWritten) override {
    if (pstm == nullptr) return STG_E_INVALIDPOINTER;
    uint64_t remaining = cb.QuadPart;
    uint64_t total_read = 0;
    uint64_t total_written = 0;
    std::vector<uint8_t> chunk(65536);
    while (remaining > 0) {
      const ULONG to_read = static_cast<ULONG>((std::min)(remaining, static_cast<uint64_t>(chunk.size())));
      ULONG got = 0;
      const HRESULT hr = Read(chunk.data(), to_read, &got);
      if (FAILED(hr)) return hr;
      if (got == 0) break;
      total_read += got;
      ULONG written = 0;
      const HRESULT whr = pstm->Write(chunk.data(), got, &written);
      total_written += written;
      if (FAILED(whr)) return whr;
      remaining -= got;
      if (got < to_read) break;
    }
    if (pcbRead != nullptr) pcbRead->QuadPart = total_read;
    if (pcbWritten != nullptr) pcbWritten->QuadPart = total_written;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Commit(DWORD) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE Revert() override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE LockRegion(ULARGE_INTEGER, ULARGE_INTEGER, DWORD) override { return STG_E_INVALIDFUNCTION; }
  HRESULT STDMETHODCALLTYPE UnlockRegion(ULARGE_INTEGER, ULARGE_INTEGER, DWORD) override {
    return STG_E_INVALIDFUNCTION;
  }

  HRESULT STDMETHODCALLTYPE Stat(STATSTG* pstatstg, DWORD grfStatFlag) override {
    if (pstatstg == nullptr) return STG_E_INVALIDPOINTER;
    *pstatstg = {};
    pstatstg->type = STGTY_STREAM;
    pstatstg->grfMode = STGM_READ;
    if (item_.has_size) pstatstg->cbSize.QuadPart = item_.size;
    if (item_.has_modified) pstatstg->mtime = item_.modified;
    if ((grfStatFlag & STATFLAG_NONAME) == 0) {
      const size_t slash = item_.relative_path.find_last_of(L'\\');
      const std::wstring name =
          slash == std::wstring::npos ? item_.relative_path : item_.relative_path.substr(slash + 1);
      const SIZE_T bytes = (name.size() + 1) * sizeof(wchar_t);
      auto* copy = static_cast<wchar_t*>(CoTaskMemAlloc(bytes));
      if (copy != nullptr) {
        std::memcpy(copy, name.c_str(), bytes);
        pstatstg->pwcsName = copy;
      }
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Clone(IStream**) override { return E_NOTIMPL; }

 private:
  ~VirtualFileStream() {
    if (stream_id_ != 0) {
      session_->RemoveStream(stream_id_);
      session_->bridge->Post(UiTask{UiTaskKind::kCloseStream, session_->session_id, stream_id_, 0, 0});
    }
  }

  std::atomic<LONG> refs_{1};
  std::shared_ptr<FileDragOut::VirtualDragSession> session_;
  std::shared_ptr<StreamPipe> pipe_;
  VirtualItem item_;
  int64_t stream_id_ = 0;
  uint64_t bytes_read_ = 0;
};

class VirtualDataObject final : public IDataObject, public IDataObjectAsyncCapability {
 public:
  VirtualDataObject(std::shared_ptr<FileDragOut::VirtualDragSession> session, std::vector<VirtualItem> items)
      : session_(std::move(session)),
        items_(std::move(items)),
        cf_descriptor_(static_cast<CLIPFORMAT>(RegisterClipboardFormatW(CFSTR_FILEDESCRIPTORW))),
        cf_contents_(static_cast<CLIPFORMAT>(RegisterClipboardFormatW(CFSTR_FILECONTENTS))) {}

  bool in_operation() const { return in_operation_.load(); }

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
    if (ppv == nullptr) return E_POINTER;
    if (riid == IID_IUnknown || riid == IID_IDataObject) {
      *ppv = static_cast<IDataObject*>(this);
      AddRef();
      return S_OK;
    }
    if (riid == IID_IDataObjectAsyncCapability) {
      *ppv = static_cast<IDataObjectAsyncCapability*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return static_cast<ULONG>(++refs_); }

  ULONG STDMETHODCALLTYPE Release() override {
    const LONG count = --refs_;
    if (count == 0) delete this;
    return static_cast<ULONG>(count);
  }

  HRESULT STDMETHODCALLTYPE GetData(FORMATETC* pformatetcIn, STGMEDIUM* pmedium) override {
    if (pformatetcIn == nullptr || pmedium == nullptr) return E_INVALIDARG;
    *pmedium = {};
    if (pformatetcIn->cfFormat == cf_descriptor_ && pformatetcIn->dwAspect == DVASPECT_CONTENT &&
        (pformatetcIn->tymed & TYMED_HGLOBAL) != 0) {
      const size_t count = items_.size();
      const SIZE_T bytes = sizeof(FILEGROUPDESCRIPTORW) +
                           (count > 0 ? (count - 1) * sizeof(FILEDESCRIPTORW) : 0);
      HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, bytes);
      if (mem == nullptr) return E_OUTOFMEMORY;
      auto* group = static_cast<FILEGROUPDESCRIPTORW*>(GlobalLock(mem));
      if (group == nullptr) {
        GlobalFree(mem);
        return E_FAIL;
      }
      group->cItems = static_cast<UINT>(count);
      for (size_t i = 0; i < count; ++i) {
        const auto& item = items_[i];
        FILEDESCRIPTORW& fd = group->fgd[i];
        fd.dwFlags = FD_ATTRIBUTES | FD_PROGRESSUI;
        fd.dwFileAttributes = item.is_dir ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL;
        if (!item.is_dir && item.has_size) {
          fd.dwFlags |= FD_FILESIZE;
          fd.nFileSizeHigh = static_cast<DWORD>(item.size >> 32);
          fd.nFileSizeLow = static_cast<DWORD>(item.size & 0xFFFFFFFFULL);
        }
        if (item.has_modified) {
          fd.dwFlags |= FD_WRITESTIME;
          fd.ftLastWriteTime = item.modified;
        }
        wcsncpy_s(fd.cFileName, MAX_PATH, item.relative_path.c_str(), _TRUNCATE);
      }
      GlobalUnlock(mem);
      pmedium->tymed = TYMED_HGLOBAL;
      pmedium->hGlobal = mem;
      return S_OK;
    }

    if (pformatetcIn->cfFormat == cf_contents_ && pformatetcIn->dwAspect == DVASPECT_CONTENT &&
        (pformatetcIn->tymed & TYMED_ISTREAM) != 0) {
      LONG index = pformatetcIn->lindex;
      if (index == -1 && items_.size() == 1) index = 0;
      if (index < 0 || static_cast<size_t>(index) >= items_.size()) return DV_E_LINDEX;
      if (items_[static_cast<size_t>(index)].is_dir) return DV_E_LINDEX;
      auto* stream = new VirtualFileStream(session_, static_cast<int32_t>(index),
                                           items_[static_cast<size_t>(index)]);
      pmedium->tymed = TYMED_ISTREAM;
      pmedium->pstm = stream;
      return S_OK;
    }

    std::lock_guard<std::mutex> lock(extras_mutex_);
    return extras_.Get(*pformatetcIn, pmedium);
  }

  HRESULT STDMETHODCALLTYPE GetDataHere(FORMATETC*, STGMEDIUM*) override { return E_NOTIMPL; }

  HRESULT STDMETHODCALLTYPE QueryGetData(FORMATETC* pformatetc) override {
    if (pformatetc == nullptr) return E_INVALIDARG;
    if (pformatetc->cfFormat == cf_descriptor_ && pformatetc->dwAspect == DVASPECT_CONTENT &&
        (pformatetc->tymed & TYMED_HGLOBAL) != 0) {
      return S_OK;
    }
    if (pformatetc->cfFormat == cf_contents_ && pformatetc->dwAspect == DVASPECT_CONTENT &&
        (pformatetc->tymed & TYMED_ISTREAM) != 0) {
      const LONG index = pformatetc->lindex;
      if (index == -1) return S_OK;
      if (index >= 0 && static_cast<size_t>(index) < items_.size() && !items_[static_cast<size_t>(index)].is_dir) {
        return S_OK;
      }
      return DV_E_LINDEX;
    }
    std::lock_guard<std::mutex> lock(extras_mutex_);
    return extras_.Has(*pformatetc) ? S_OK : DV_E_FORMATETC;
  }

  HRESULT STDMETHODCALLTYPE GetCanonicalFormatEtc(FORMATETC*, FORMATETC* pformatetcOut) override {
    if (pformatetcOut == nullptr) return E_POINTER;
    pformatetcOut->ptd = nullptr;
    return E_NOTIMPL;
  }

  HRESULT STDMETHODCALLTYPE SetData(FORMATETC* pformatetc, STGMEDIUM* pmedium, BOOL fRelease) override {
    std::lock_guard<std::mutex> lock(extras_mutex_);
    return extras_.Set(pformatetc, pmedium, fRelease);
  }

  HRESULT STDMETHODCALLTYPE EnumFormatEtc(DWORD dwDirection, IEnumFORMATETC** ppenumFormatEtc) override {
    if (dwDirection != DATADIR_GET) return E_NOTIMPL;
    std::vector<FORMATETC> formats;
    formats.push_back(FORMATETC{cf_descriptor_, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL});
    formats.push_back(FORMATETC{cf_contents_, nullptr, DVASPECT_CONTENT, -1, TYMED_ISTREAM});
    {
      std::lock_guard<std::mutex> lock(extras_mutex_);
      extras_.AppendTo(formats);
    }
    return SHCreateStdEnumFmtEtc(static_cast<UINT>(formats.size()), formats.data(), ppenumFormatEtc);
  }

  HRESULT STDMETHODCALLTYPE DAdvise(FORMATETC*, DWORD, IAdviseSink*, DWORD*) override { return OLE_E_ADVISENOTSUPPORTED; }
  HRESULT STDMETHODCALLTYPE DUnadvise(DWORD) override { return OLE_E_ADVISENOTSUPPORTED; }
  HRESULT STDMETHODCALLTYPE EnumDAdvise(IEnumSTATDATA**) override { return OLE_E_ADVISENOTSUPPORTED; }

  // IDataObjectAsyncCapability: lets Windows Explorer copy files on its own background thread without blocking Flutter.
  HRESULT STDMETHODCALLTYPE SetAsyncMode(BOOL fDoOpAsync) override {
    async_mode_.store(fDoOpAsync != FALSE);
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE GetAsyncMode(BOOL* pfIsOpAsync) override {
    if (pfIsOpAsync == nullptr) return E_POINTER;
    *pfIsOpAsync = async_mode_.load() ? VARIANT_TRUE : VARIANT_FALSE;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE StartOperation(IBindCtx*) override {
    in_operation_.store(true);
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE InOperation(BOOL* pfInAsyncOp) override {
    if (pfInAsyncOp == nullptr) return E_POINTER;
    *pfInAsyncOp = in_operation_.load() ? VARIANT_TRUE : VARIANT_FALSE;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE EndOperation(HRESULT, IBindCtx*, DWORD) override {
    in_operation_.store(false);
    return S_OK;
  }

 private:
  ~VirtualDataObject() {
    session_->bridge->Post(UiTask{UiTaskKind::kEndSession, session_->session_id, 0, 0, 0});
  }

  std::atomic<LONG> refs_{1};
  std::shared_ptr<FileDragOut::VirtualDragSession> session_;
  std::vector<VirtualItem> items_;
  CLIPFORMAT cf_descriptor_ = 0;
  CLIPFORMAT cf_contents_ = 0;
  std::atomic<bool> async_mode_{true};
  std::atomic<bool> in_operation_{false};
  std::mutex extras_mutex_;
  ExtraFormats extras_;
};

std::optional<int64_t> ReadInt64(const flutter::EncodableMap& map, const char* key) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return std::nullopt;
  if (const auto* v = std::get_if<int64_t>(&it->second)) return *v;
  if (const auto* v = std::get_if<int32_t>(&it->second)) return static_cast<int64_t>(*v);
  return std::nullopt;
}

}  // namespace

FileDragOut::FileDragOut(flutter::BinaryMessenger* messenger, HWND owner_window, HWND content_window)
    : owner_window_(owner_window),
      content_window_(content_window),
      bridge_(std::make_shared<UiBridge>(owner_window)) {
  ole_initialized_ = SUCCEEDED(OleInitialize(nullptr));
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "sshairy/file_drag_out", &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    HandleMethodCall(call, std::move(result));
  });
}

FileDragOut::~FileDragOut() {
  Shutdown();
  if (ole_initialized_) {
    OleUninitialize();
    ole_initialized_ = false;
  }
}

void FileDragOut::Shutdown() {
  if (bridge_) bridge_->Disable();
  for (const auto& [id, session] : sessions_) {
    session->AbortAll();
  }
  sessions_.clear();
  channel_.reset();
}

void FileDragOut::DrainTasks() {
  if (!bridge_ || !channel_) return;
  auto tasks = bridge_->TakeAll();
  for (const auto& task : tasks) {
    switch (task.kind) {
      case UiTaskKind::kOpenStream:
        channel_->InvokeMethod(
            "openStream",
            std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
                {flutter::EncodableValue("sessionId"), flutter::EncodableValue(task.session_id)},
                {flutter::EncodableValue("streamId"), flutter::EncodableValue(task.stream_id)},
                {flutter::EncodableValue("index"), flutter::EncodableValue(task.index)},
            }));
        break;
      case UiTaskKind::kReadStream:
        channel_->InvokeMethod(
            "readStream",
            std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
                {flutter::EncodableValue("sessionId"), flutter::EncodableValue(task.session_id)},
                {flutter::EncodableValue("streamId"), flutter::EncodableValue(task.stream_id)},
                {flutter::EncodableValue("maxBytes"), flutter::EncodableValue(task.max_bytes)},
            }));
        break;
      case UiTaskKind::kCloseStream:
        channel_->InvokeMethod(
            "closeStream",
            std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
                {flutter::EncodableValue("sessionId"), flutter::EncodableValue(task.session_id)},
                {flutter::EncodableValue("streamId"), flutter::EncodableValue(task.stream_id)},
            }));
        break;
      case UiTaskKind::kEndSession:
        sessions_.erase(task.session_id);
        channel_->InvokeMethod(
            "endSession",
            std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
                {flutter::EncodableValue("sessionId"), flutter::EncodableValue(task.session_id)},
            }));
        break;
    }
  }
}

void FileDragOut::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto& method = call.method_name();
  if (method == "startLocal") {
    StartLocal(call.arguments(), std::move(result));
  } else if (method == "startVirtual") {
    StartVirtual(call.arguments(), std::move(result));
  } else if (method == "streamChunk") {
    HandleStreamChunk(call.arguments(), std::move(result));
  } else if (method == "streamError") {
    HandleStreamError(call.arguments(), std::move(result));
  } else {
    result->NotImplemented();
  }
}

void FileDragOut::StartLocal(
    const flutter::EncodableValue* arguments,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (dragging_ || !ole_initialized_) {
    result->Success(flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("outcome"), flutter::EncodableValue("cancelled")},
    }));
    return;
  }
  const auto* map = arguments ? std::get_if<flutter::EncodableMap>(arguments) : nullptr;
  if (map == nullptr) {
    result->Error("invalid_args", "Expected argument map");
    return;
  }
  const auto paths_it = map->find(flutter::EncodableValue("paths"));
  const auto* list = paths_it != map->end() ? std::get_if<flutter::EncodableList>(&paths_it->second) : nullptr;
  if (list == nullptr || list->empty()) {
    result->Error("invalid_args", "Expected non-empty paths");
    return;
  }
  std::vector<std::wstring> paths;
  paths.reserve(list->size());
  for (const auto& entry : *list) {
    const auto* text = std::get_if<std::string>(&entry);
    if (text == nullptr || text->empty()) continue;
    std::wstring wide = Utf16(*text);
    if (!wide.empty()) paths.push_back(std::move(wide));
  }
  if (paths.empty() || (GetAsyncKeyState(VK_LBUTTON) & 0x8000) == 0) {
    result->Success(flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("outcome"), flutter::EncodableValue("cancelled")},
    }));
    return;
  }

  dragging_ = true;
  ReleaseCapture();
  auto* data_obj = new LocalDataObject(std::move(paths));
  auto* drop_source = new AppDropSource(owner_window_, content_window_);
  DWORD effect = DROPEFFECT_NONE;
  const HRESULT hr = DoDragDrop(data_obj, drop_source, DROPEFFECT_COPY, &effect);
  const bool internal = drop_source->dropped_internal();
  const POINT pt = drop_source->drop_client_point();
  data_obj->Release();
  drop_source->Release();
  dragging_ = false;

  flutter::EncodableMap reply;
  if (internal) {
    reply[flutter::EncodableValue("outcome")] = flutter::EncodableValue("internal");
    reply[flutter::EncodableValue("x")] = flutter::EncodableValue(static_cast<double>(pt.x));
    reply[flutter::EncodableValue("y")] = flutter::EncodableValue(static_cast<double>(pt.y));
  } else if (hr == DRAGDROP_S_DROP && effect != DROPEFFECT_NONE) {
    reply[flutter::EncodableValue("outcome")] = flutter::EncodableValue("copied");
  } else {
    reply[flutter::EncodableValue("outcome")] = flutter::EncodableValue("cancelled");
  }
  result->Success(flutter::EncodableValue(reply));
}

void FileDragOut::StartVirtual(
    const flutter::EncodableValue* arguments,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (dragging_ || !ole_initialized_) {
    result->Success(flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("outcome"), flutter::EncodableValue("cancelled")},
        {flutter::EncodableValue("async"), flutter::EncodableValue(false)},
    }));
    return;
  }
  const auto* map = arguments ? std::get_if<flutter::EncodableMap>(arguments) : nullptr;
  if (map == nullptr) {
    result->Error("invalid_args", "Expected argument map");
    return;
  }
  const auto session_id = ReadInt64(*map, "sessionId");
  const auto items_it = map->find(flutter::EncodableValue("items"));
  const auto* list = items_it != map->end() ? std::get_if<flutter::EncodableList>(&items_it->second) : nullptr;
  if (!session_id || list == nullptr || list->empty()) {
    result->Error("invalid_args", "Expected sessionId and non-empty items");
    return;
  }

  std::vector<VirtualItem> items;
  items.reserve(list->size());
  for (const auto& raw : *list) {
    const auto* item_map = std::get_if<flutter::EncodableMap>(&raw);
    if (item_map == nullptr) {
      result->Error("invalid_args", "Expected item map");
      return;
    }
    const auto path_it = item_map->find(flutter::EncodableValue("path"));
    const auto* path_str = path_it != item_map->end() ? std::get_if<std::string>(&path_it->second) : nullptr;
    if (path_str == nullptr || path_str->empty()) {
      result->Error("invalid_args", "Expected non-empty item path");
      return;
    }
    std::wstring wide = Utf16(*path_str);
    if (wide.empty() || wide.size() >= MAX_PATH) {
      result->Error("invalid_args", "Item path invalid or exceeds MAX_PATH");
      return;
    }

    VirtualItem item;
    item.relative_path = std::move(wide);
    const auto dir_it = item_map->find(flutter::EncodableValue("isDir"));
    if (dir_it != item_map->end()) {
      if (const auto* b = std::get_if<bool>(&dir_it->second)) item.is_dir = *b;
    }
    if (const auto size = ReadInt64(*item_map, "size"); size && *size >= 0) {
      item.has_size = true;
      item.size = static_cast<uint64_t>(*size);
    }
    if (const auto modified = ReadInt64(*item_map, "modifiedMs")) {
      item.has_modified = true;
      item.modified = EpochMsToFileTime(*modified);
    }
    items.push_back(std::move(item));
  }

  if (items.empty() || (GetAsyncKeyState(VK_LBUTTON) & 0x8000) == 0) {
    result->Success(flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("outcome"), flutter::EncodableValue("cancelled")},
        {flutter::EncodableValue("async"), flutter::EncodableValue(false)},
    }));
    return;
  }

  auto session = std::make_shared<VirtualDragSession>(*session_id, bridge_);
  sessions_[*session_id] = session;

  dragging_ = true;
  ReleaseCapture();
  auto* data_obj = new VirtualDataObject(session, std::move(items));
  auto* drop_source = new AppDropSource(owner_window_, content_window_);
  DWORD effect = DROPEFFECT_NONE;
  const HRESULT hr = DoDragDrop(data_obj, drop_source, DROPEFFECT_COPY, &effect);
  const bool internal = drop_source->dropped_internal();
  const POINT pt = drop_source->drop_client_point();
  const bool async_op = data_obj->in_operation();
  data_obj->Release();
  drop_source->Release();
  dragging_ = false;

  flutter::EncodableMap reply;
  reply[flutter::EncodableValue("async")] = flutter::EncodableValue(async_op);
  reply[flutter::EncodableValue("sessionCreated")] = flutter::EncodableValue(true);
  if (internal) {
    reply[flutter::EncodableValue("outcome")] = flutter::EncodableValue("internal");
    reply[flutter::EncodableValue("x")] = flutter::EncodableValue(static_cast<double>(pt.x));
    reply[flutter::EncodableValue("y")] = flutter::EncodableValue(static_cast<double>(pt.y));
  } else if (hr == DRAGDROP_S_DROP && effect != DROPEFFECT_NONE) {
    reply[flutter::EncodableValue("outcome")] = flutter::EncodableValue("copied");
  } else {
    reply[flutter::EncodableValue("outcome")] = flutter::EncodableValue("cancelled");
  }
  result->Success(flutter::EncodableValue(reply));
}

void FileDragOut::HandleStreamChunk(
    const flutter::EncodableValue* arguments,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto* map = arguments ? std::get_if<flutter::EncodableMap>(arguments) : nullptr;
  if (map == nullptr) {
    result->Success();
    return;
  }
  const auto session_id = ReadInt64(*map, "sessionId");
  const auto stream_id = ReadInt64(*map, "streamId");
  const auto bytes_it = map->find(flutter::EncodableValue("bytes"));
  const auto* bytes =
      bytes_it != map->end() ? std::get_if<std::vector<uint8_t>>(&bytes_it->second) : nullptr;
  if (session_id && stream_id && bytes != nullptr) {
    if (const auto it = sessions_.find(*session_id); it != sessions_.end()) {
      if (auto pipe = it->second->FindStream(*stream_id)) {
        std::lock_guard<std::mutex> lock(pipe->mutex);
        pipe->read_in_flight = false;
        if (bytes->empty()) {
          pipe->eof = true;
        } else {
          pipe->buffer.insert(pipe->buffer.end(), bytes->begin(), bytes->end());
        }
        if (pipe->event != nullptr) SetEvent(pipe->event);
      }
    }
  }
  result->Success();
}

void FileDragOut::HandleStreamError(
    const flutter::EncodableValue* arguments,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto* map = arguments ? std::get_if<flutter::EncodableMap>(arguments) : nullptr;
  if (map == nullptr) {
    result->Success();
    return;
  }
  const auto session_id = ReadInt64(*map, "sessionId");
  const auto stream_id = ReadInt64(*map, "streamId");
  if (session_id && stream_id) {
    if (const auto it = sessions_.find(*session_id); it != sessions_.end()) {
      if (auto pipe = it->second->FindStream(*stream_id)) {
        std::lock_guard<std::mutex> lock(pipe->mutex);
        pipe->read_in_flight = false;
        pipe->failed = true;
        if (pipe->event != nullptr) SetEvent(pipe->event);
      }
    }
  }
  result->Success();
}
