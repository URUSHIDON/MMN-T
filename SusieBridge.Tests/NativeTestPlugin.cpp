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
