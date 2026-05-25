// Flat C wrapper around Tesseract's C++ API, designed for direct invocation
// from wasmtime-rb (or any host that wants to call exported wasm symbols
// without embind). Replaces lib.cpp's Embind/Emval glue so the resulting
// binary exports plain C symbols and needs far fewer host imports.
//
// API:
//   ocr_create()                                     -> opaque OCRSession*
//   ocr_destroy(s)
//   ocr_load_model(s, bytes, length)                 -> 0 on success
//   ocr_load_image(s, width, height, rgba_bytes)     -> 0 on success
//   ocr_load_image_bytes(s, encoded_bytes, length)   -> 0 on success
//   ocr_get_text(s)                                  -> malloc'd UTF-8, NUL-terminated
//   ocr_free_string(s)                               -> release ocr_get_text result
//
// Memory ownership:
//   - ocr_load_image{,_bytes} copies the pixel data into a Leptonica Pix
//     owned by the session, so the caller can free the input buffer
//     immediately.
//   - ocr_get_text returns a fresh allocation; pair with ocr_free_string.

#include <leptonica/allheaders.h>
#include <tesseract/baseapi.h>

#include <cstdint>
#include <cstring>

struct OCRSession {
  tesseract::TessBaseAPI api;
  PIX* current_pix = nullptr;
  bool model_loaded = false;

  ~OCRSession() {
    if (current_pix) pixDestroy(&current_pix);
    api.End();
  }
};

// Decode an image blob (PNG/JPEG/TIFF/...) via Leptonica's built-in readers.
// Matches what the tesseract CLI does, which is critical for layout analysis
// quality.
static PIX* read_image_mem(const uint8_t* bytes, size_t length) {
  return pixReadMem(bytes, length);
}

extern "C" {

OCRSession* ocr_create() {
  return new OCRSession{};
}

void ocr_destroy(OCRSession* s) {
  delete s;
}

// Initialize Tesseract with traineddata bytes. Returns 0 on success.
int ocr_load_model(OCRSession* s, const char* data, int length) {
  int result = s->api.Init(
      data, length, "eng", tesseract::OEM_DEFAULT,
      /*configs=*/nullptr, /*configs_size=*/0,
      /*vars_vec=*/nullptr, /*vars_values=*/nullptr,
      /*set_only_non_debug_params=*/false,
      /*reader=*/nullptr);
  if (result == 0) s->model_loaded = true;
  return result;
}

// Load an image as raw RGBA bytes (4 bytes per pixel, row-major, no padding).
// The bytes are copied; caller may free the buffer immediately.
int ocr_load_image(OCRSession* s, int width, int height, const uint8_t* rgba) {
  if (width <= 0 || height <= 0) return -1;

  if (s->current_pix) {
    pixDestroy(&s->current_pix);
    s->api.Clear();
  }

  s->current_pix = pixCreate(width, height, 32);
  if (!s->current_pix) return -2;

  std::memcpy(pixGetData(s->current_pix), rgba,
              static_cast<size_t>(width) * height * 4);

  s->api.SetPageSegMode(tesseract::PSM_AUTO);
  s->api.SetImage(s->current_pix);
  return 0;
}

// Load an image directly from encoded bytes (PNG, JPEG, TIFF, ...) using
// Leptonica's built-in readers. This matches what tesseract's CLI does — it
// reads the bytes through pixReadStream and lets Leptonica handle decoding,
// orientation detection, and pix construction. Critical for page segmentation
// results to match the CLI.
int ocr_load_image_bytes(OCRSession* s, const uint8_t* bytes, int length) {
  if (!bytes || length <= 0) return -1;

  if (s->current_pix) {
    pixDestroy(&s->current_pix);
    s->api.Clear();
  }

  s->current_pix = read_image_mem(bytes, static_cast<size_t>(length));
  if (!s->current_pix) return -2;

  s->api.SetPageSegMode(tesseract::PSM_AUTO);
  s->api.SetImage(s->current_pix);
  return 0;
}

// Returns a fresh malloc'd UTF-8 string (NUL terminated). Caller frees with
// ocr_free_string. Returns nullptr on error.
char* ocr_get_text(OCRSession* s) {
  if (!s->model_loaded || !s->current_pix) return nullptr;
  return s->api.GetUTF8Text();
}

void ocr_free_string(char* str) {
  delete[] str;
}

}  // extern "C"
