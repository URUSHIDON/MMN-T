#include <windows.h>
#include <wchar.h>
#include <string.h>

extern "C" __declspec(dllexport) int __stdcall GetPluginInfoW(
    int infoNumber, wchar_t* buffer, int bufferLength)
{
    const wchar_t* values[] = {
        L"00IN",
        L"MangaMeeyaNext CI Test IF",
        L"tst",
        L"CI Susie image plugin"
    };
    // 初期化失敗の分離試験では、ファイル名にbad-pluginを含む複製DLLだけ失敗させる。
    HMODULE module = nullptr;
    wchar_t modulePath[MAX_PATH] = {};
    if (GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            reinterpret_cast<LPCWSTR>(&GetPluginInfoW), &module) &&
        GetModuleFileNameW(module, modulePath, MAX_PATH) > 0 &&
        wcsstr(modulePath, L"bad-plugin") != nullptr)
        return -1;

    if (infoNumber < 0 || infoNumber >= 4 || buffer == nullptr || bufferLength <= 0)
        return -1;
    size_t length = wcslen(values[infoNumber]);
    if (length + 1 > static_cast<size_t>(bufferLength))
        return -1;
    memcpy(buffer, values[infoNumber], (length + 1) * sizeof(wchar_t));
    return static_cast<int>(length);
}

extern "C" __declspec(dllexport) int __stdcall IsSupportedW(
    const wchar_t* fileName, const void* header)
{
    if (fileName == nullptr || header == nullptr ||
        memcmp(header, "test", 4) != 0)
        return 0;
    const wchar_t* extension = wcsrchr(fileName, L'.');
    return extension != nullptr && _wcsicmp(extension, L".tst") == 0 ? 1 : 0;
}

#pragma pack(push, 1)
struct SusiePictureInfo
{
    LONG left, top, width, height;
    WORD x_density, y_density;
    short colorDepth;
#ifdef _WIN64
    char dummy[2];
#endif
    HLOCAL hInfo;
};
#pragma pack(pop)

extern "C" __declspec(dllexport) int __stdcall GetPictureInfoW(
    const wchar_t* fileName, LONG_PTR lengthOrOffset, unsigned int flags, SusiePictureInfo* info)
{
    if (fileName == nullptr || info == nullptr)
        return 1;
    const bool memoryInput = flags == 1;
    if (memoryInput)
    {
        if (lengthOrOffset != 7 ||
            memcmp(reinterpret_cast<const BYTE*>(fileName), "MMNTEST", 7) != 0)
            return 2;
    }
    else
    {
        if (lengthOrOffset != 0 || flags != 0)
            return 1;
        const wchar_t* extension = wcsrchr(fileName, L'.');
        if (extension == nullptr || _wcsicmp(extension, L".tst") != 0)
            return 2;
    }
    info->left = 1;
    info->top = 2;
    info->width = memoryInput ? 320 : 640;
    info->height = memoryInput ? 240 : 480;
    info->x_density = 96;
    info->y_density = 96;
    info->colorDepth = 24;
    info->hInfo = nullptr;
    return 0;
}


extern "C" __declspec(dllexport) int __stdcall GetPictureW(
    const wchar_t* fileName, LONG_PTR lengthOrOffset, unsigned int flags,
    HLOCAL* infoHandle, HLOCAL* bitsHandle,
    int (__stdcall* progress)(int, int, LONG_PTR), LONG_PTR userData)
{
    if (fileName == nullptr || infoHandle == nullptr || bitsHandle == nullptr ||
        progress == nullptr)
        return 8;
    const bool memoryInput = flags == 1;
    if (memoryInput)
    {
        if (lengthOrOffset != 7 ||
            memcmp(reinterpret_cast<const BYTE*>(fileName), "MMNTEST", 7) != 0)
            return 2;
    }
    else
    {
        if (lengthOrOffset != 0 || flags != 0)
            return 8;
        // ネイティブクラッシュ隔離の結合試験用。Bridgeプロセスを意図的にFailFastさせる。
        if (wcsstr(fileName, L"native-crash") != nullptr)
            RaiseFailFastException(nullptr, nullptr, 0);
        const wchar_t* extension = wcsrchr(fileName, L'.');
        if (extension == nullptr || _wcsicmp(extension, L".tst") != 0)
            return 2;
    }
    // ProcessManagerの直列化・キャンセル/タイムアウト試験用。
    // 長時間処理中も同一プラグインへの別要求が混線せず、異常時はBridge単位で破棄できること。
    if (!memoryInput && wcsstr(fileName, L"very-slow") != nullptr)
        Sleep(3000);
    else if (!memoryInput && wcsstr(fileName, L"serialized") != nullptr)
        Sleep(350);

    *infoHandle = nullptr;
    *bitsHandle = nullptr;
    HLOCAL info = LocalAlloc(LMEM_FIXED, sizeof(BITMAPINFOHEADER));
    HLOCAL bits = LocalAlloc(LMEM_FIXED, 16);
    if (info == nullptr || bits == nullptr) {
        if (info != nullptr) LocalFree(info);
        if (bits != nullptr) LocalFree(bits);
        return 4;
    }
    BITMAPINFOHEADER* header = reinterpret_cast<BITMAPINFOHEADER*>(info);
    ZeroMemory(header, sizeof(*header));
    header->biSize = sizeof(BITMAPINFOHEADER);
    header->biWidth = 2;
    header->biHeight = 2;
    header->biPlanes = 1;
    header->biBitCount = 24;
    header->biCompression = BI_RGB;
    header->biSizeImage = 16;
    header->biXPelsPerMeter = 3780;
    header->biYPelsPerMeter = 3780;
    const BYTE pixels[16] = {
        0x01,0x02,0x03,0x04,0x05,0x06,0x00,0x00,
        0x07,0x08,0x09,0x0A,0x0B,0x0C,0x00,0x00
    };
    memcpy(bits, pixels, sizeof(pixels));
    *infoHandle = info;
    *bitsHandle = bits;
    progress(0, 1, userData);
    progress(1, 1, userData);
    return 0;
}
