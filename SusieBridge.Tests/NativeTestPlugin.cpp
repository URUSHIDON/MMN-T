#include <windows.h>
#include <wchar.h>

extern "C" __declspec(dllexport) int __stdcall GetPluginInfoW(
    int infoNumber, wchar_t* buffer, int bufferLength)
{
    const wchar_t* values[] = {
        L"00IN",
        L"MangaMeeyaNext CI Test IF",
        L"tst",
        L"CI Susie image plugin"
    };
    if (infoNumber < 0 || infoNumber >= 4 || buffer == nullptr || bufferLength <= 0)
        return -1;
    size_t length = wcslen(values[infoNumber]);
    if (length + 1 > static_cast<size_t>(bufferLength))
        return -1;
    memcpy(buffer, values[infoNumber], (length + 1) * sizeof(wchar_t));
    return static_cast<int>(length);
}

extern "C" __declspec(dllexport) int __stdcall IsSupportedW(
    HWND, const wchar_t* fileName, void*)
{
    if (fileName == nullptr)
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
    if (fileName == nullptr || info == nullptr || lengthOrOffset != 0 || flags != 0)
        return 1;
    const wchar_t* extension = wcsrchr(fileName, L'.');
    if (extension == nullptr || _wcsicmp(extension, L".tst") != 0)
        return 2;
    info->left = 1;
    info->top = 2;
    info->width = 640;
    info->height = 480;
    info->x_density = 96;
    info->y_density = 96;
    info->colorDepth = 24;
    info->hInfo = nullptr;
    return 0;
}
