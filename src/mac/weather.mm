// Mimo · (c) 2026 Emilly Budri · MIT License · https://github.com/emillybudri/mimo
#include "mac.h"

#include <algorithm>
#include <cwctype>

namespace {

constexpr float kW = 270.f, kH = 156.f, kP = 18.f, kIcon = 56.f;
constexpr ULONGLONG kMinute = 60000, kEvery = 30 * kMinute, kRetry = 5 * kMinute, kExpires = 180 * kMinute;
constexpr ULONGLONG kFirstRetry = 15000;
constexpr int kPatience = 4;  // right after login Shortcuts may not answer yet
constexpr wchar_t kWeatherApp[] = L"/System/Applications/Weather.app";
NSString* const kShortcut = @"Mimo Clima";

enum : UINT { kOpen = kWidgetCommand, kRefresh, kInstall };
enum class Status { Waiting, Ready, Failed, Missing };

struct Report {
    std::wstring temperature, condition, high, low, city;
};

class Weather;

Report g_report;
Status g_status = Status::Waiting;
ULONGLONG g_readAt = 0, g_nextAt = 0;
bool g_busy = false;
int g_failures = 0;
std::vector<Weather*> g_open;

std::wstring Degrees(const std::wstring& s) {
    size_t n = !s.empty() && (s[0] == L'-' || s[0] == L'\u2212') ? 1 : 0;
    size_t start = n;
    while (n < s.size() && std::iswdigit(s[n])) n++;
    return n > start ? s.substr(0, n) + L"°" : L"";
}

// The address goes from the street to the country: keep only the city
std::wstring City(std::vector<std::wstring> address) {
    if (address.size() > 1) address.pop_back();
    for (auto line = address.rbegin(); line != address.rend(); ++line) {
        std::vector<std::wstring> words;
        for (const auto& word : Split(*line, L' '))
            if (!word.empty() && std::none_of(word.begin(), word.end(), [](wchar_t ch) { return std::iswdigit(ch); })) words.push_back(word);
        if (words.size() > 1 && words.back().size() == 2 && std::iswupper(words.back()[0]) && std::iswupper(words.back()[1])) words.pop_back();
        std::wstring city;
        for (const auto& word : words) city += (city.empty() ? L"" : L" ") + word;
        while (!city.empty() && city.back() == L',') city.pop_back();
        if (!city.empty()) return city;
    }
    return {};
}

bool Parse(const std::wstring& text, Report& out) {
    std::vector<std::wstring> address;
    for (const auto& line : Lines(text)) {
        if (!address.empty()) {
            address.push_back(Trim(line));
            continue;
        }
        size_t eq = line.find(L'=');
        if (eq == std::wstring::npos) continue;
        std::wstring key = line.substr(0, eq), value = Trim(line.substr(eq + 1));
        if (key == L"Temperature") out.temperature = Degrees(value);
        else if (key == L"Condition") out.condition = value;
        else if (key == L"High") out.high = Degrees(value);
        else if (key == L"Low") out.low = Degrees(value);
        else if (key == L"Location") address.push_back(value);
    }
    out.city = City(address);
    return !out.temperature.empty();
}

NSString* Symbol(const std::wstring& condition, int hour) {
    std::wstring c = Lower(condition);
    auto has = [&](std::initializer_list<const wchar_t*> words) {
        return std::any_of(words.begin(), words.end(), [&](const wchar_t* word) { return c.find(word) != std::wstring::npos; });
    };
    bool night = hour < 6 || hour >= 18;
    if (has({L"trovoada", L"tempestade", L"thunder", L"storm"})) return @"cloud.bolt.rain.fill";
    if (has({L"neve", L"nevasca", L"granizo", L"snow", L"blizzard", L"sleet", L"hail", L"flurries"})) return @"cloud.snow.fill";
    if (has({L"chuva", L"garoa", L"chuvisco", L"pancada", L"rain", L"drizzle", L"shower"})) return @"cloud.rain.fill";
    if (has({L"neblina", L"nevoeiro", L"névoa", L"bruma", L"fumaça", L"fog", L"haze", L"smok", L"mist"})) return @"cloud.fog.fill";
    if (has({L"parcialmente", L"partly", L"predominantemente limpo", L"predominantemente ensolarado", L"mostly clear", L"mostly sunny"}))
        return night ? @"cloud.moon.fill" : @"cloud.sun.fill";
    if (has({L"nublado", L"encoberto", L"cloud", L"overcast"})) return @"cloud.fill";
    if (has({L"vento", L"ventania", L"brisa", L"wind", L"breez"})) return @"wind";
    return night ? @"moon.stars.fill" : @"sun.max.fill";
}

ID2D1Bitmap* DrawSymbol(NSString* name, const D2D1_COLOR_F& color, float px) {
    NSColor* tint = [NSColor colorWithSRGBRed:color.r green:color.g blue:color.b alpha:1];
    NSImageSymbolConfiguration* look = [[NSImageSymbolConfiguration configurationWithPointSize:kIcon * 0.7 weight:NSFontWeightRegular]
        configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:tint]];
    NSImage* image = [[NSImage imageWithSystemSymbolName:name accessibilityDescription:nil] imageWithSymbolConfiguration:look];
    auto side = static_cast<size_t>(std::ceil(kIcon * px));
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef cg = CGBitmapContextCreate(nullptr, side, side, 8, 0, space, static_cast<uint32_t>(kCGImageAlphaPremultipliedLast));
    CGColorSpaceRelease(space);
    if (!image || !cg) {
        CGContextRelease(cg);
        return nullptr;
    }
    CGContextScaleCTM(cg, px, px);
    CGFloat fit = std::min({1.0, kIcon / image.size.width, kIcon / image.size.height});
    NSSize size = NSMakeSize(image.size.width * fit, image.size.height * fit);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:cg flipped:NO];
    [image drawInRect:NSMakeRect(kIcon - size.width, (kIcon - size.height) / 2, size.width, size.height)];
    [NSGraphicsContext restoreGraphicsState];
    CGImageRef drawn = CGBitmapContextCreateImage(cg);
    CGContextRelease(cg);
    return drawn ? new ID2D1Bitmap{drawn, {kIcon, kIcon}} : nullptr;
}

NSString* RunShortcuts(NSArray<NSString*>* arguments) {
    NSTask* task = [NSTask new];
    NSPipe* pipe = [NSPipe pipe];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/shortcuts"];
    task.arguments = arguments;
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;  // it waits for input otherwise
    task.standardOutput = pipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return nil;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (task.running) [task terminate];
    });
    NSData* data = [pipe.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
    [task waitUntilExit];
    return task.terminationStatus == 0 && data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

void Finish(NSString* output, bool installed);

void Fetch() {
    if (g_busy) return;
    g_busy = true;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString* output = RunShortcuts(@[ @"run", kShortcut ]);
        bool installed = output || [[RunShortcuts(@[ @"list" ]) componentsSeparatedByString:@"\n"] containsObject:kShortcut];
        dispatch_async(dispatch_get_main_queue(), ^{
            Finish(output, installed);
        });
    });
}

class Weather final : public Widget {
public:
    Weather() { g_open.push_back(this); }

    ~Weather() override {
        g_open.erase(std::remove(g_open.begin(), g_open.end(), this), g_open.end());
        ReleaseResources();
    }

    void Load(const Ini& ini) override {
        title_ = ini.Get(id, L"Titulo");
        Tick();
    }

    D2D1_SIZE_F Size() override { return {kW, kH}; }

    void Draw(Canvas& c) override {
        c.Panel(kW, kH);
        TextStyle small;
        small.size = 13.f;
        if (g_status != Status::Ready) {
            small.align = Align::Center;
            small.middle = small.wrap = true;
            const wchar_t* text = g_status == Status::Missing ? T(L"Clique para adicionar o atalho Mimo Clima, que lê o clima da Apple",
                                                                  L"Click to add the Mimo Clima shortcut, which reads Apple's weather")
                                  : g_status == Status::Failed ? T(L"Não foi possível ler o clima", L"Could not read the weather")
                                                               : T(L"Lendo o clima…", L"Reading the weather…");
            c.Text(text, D2D1::RectF(kP, kP, kW - kP, kH - kP), small, c.theme.muted);
            return;
        }
        TextStyle title;
        title.size = 15.f;
        title.weight = DWRITE_FONT_WEIGHT_SEMI_BOLD;
        c.Text(title_.empty() ? g_report.city : title_, D2D1::RectF(kP, 14, kW - kP, 38), title, c.theme.text);
        TextStyle big;
        big.size = 54.f;
        big.weight = DWRITE_FONT_WEIGHT_BOLD;
        big.middle = true;
        c.Text(g_report.temperature, D2D1::RectF(kP, 36, kW - kP - kIcon, 102), big, c.theme.text);
        DrawIcon(c);
        TextStyle condition;
        condition.size = 14.f;
        c.Text(g_report.condition, D2D1::RectF(kP, 102, kW - kP, 122), condition, c.theme.text);
        if (!g_report.high.empty() && !g_report.low.empty())
            c.Text(T(L"Máx. ", L"High ") + g_report.high + T(L"  ·  Mín. ", L"  ·  Low ") + g_report.low, D2D1::RectF(kP, 124, kW - kP, 144),
                   small, c.theme.muted);
    }

    DWORD NextUpdate() override {
        if (g_busy) return INFINITE;
        ULONGLONG now = GetTickCount64();
        return static_cast<DWORD>(g_nextAt > now ? g_nextAt - now + 100 : 1000);
    }

    void Tick() override {
        if (GetTickCount64() >= g_nextAt) Fetch();
    }

    void Mouse(UINT msg, float, float) override {
        if (msg != WM_LBUTTONUP) return;
        if (g_status == Status::Missing) Install();
        else mac::Open(kWeatherApp);
    }

    void Menu(HMENU m) override {
        AppendMenuW(m, MF_STRING, kOpen, T(L"Abrir o Clima", L"Open Weather"));
        AppendMenuW(m, MF_STRING | (g_busy ? MF_GRAYED : 0), kRefresh, T(L"Atualizar agora", L"Refresh now"));
        if (g_status == Status::Missing) AppendMenuW(m, MF_STRING, kInstall, T(L"Adicionar o atalho…", L"Add the shortcut…"));
    }

    bool Command(UINT cmd) override {
        if (cmd == kOpen) mac::Open(kWeatherApp);
        if (cmd == kRefresh) Fetch();
        if (cmd == kInstall) Install();
        return false;
    }

    void ReleaseResources() override {
        SafeRelease(icon_);
        symbol_ = nil;
    }

private:
    void DrawIcon(Canvas& c) {
        NSString* symbol = Symbol(g_report.condition, Now().wHour);
        if (!icon_ || ![symbol isEqual:symbol_] || iconPx_ != Px()) {
            SafeRelease(icon_);
            icon_ = DrawSymbol(symbol, c.theme.accent, Px());
            symbol_ = symbol;
            iconPx_ = Px();
        }
        if (icon_) c.rt->DrawBitmap(icon_, D2D1::RectF(kW - kP - kIcon, 41, kW - kP, 41 + kIcon), 1.f, D2D1_BITMAP_INTERPOLATION_MODE_LINEAR);
    }

    static void Install() {
        NSString* file = [NSBundle.mainBundle pathForResource:kShortcut ofType:@"shortcut"];
        if (!file) return;
        mac::Open(Wide(file));
        g_nextAt = GetTickCount64() + kMinute;
        for (Weather* w : g_open) app::Redraw(*w);
    }

    std::wstring title_;
    ID2D1Bitmap* icon_ = nullptr;
    NSString* symbol_ = nil;
    float iconPx_ = 0.f;
};

void Finish(NSString* output, bool installed) {
    g_busy = false;
    ULONGLONG now = GetTickCount64();
    Report report;
    if (output && Parse(Wide(output), report)) {
        g_report = report;
        g_status = Status::Ready;
        g_readAt = now;
        g_failures = 0;
        g_nextAt = now + kEvery;
    } else {
        g_failures = std::min(g_failures + 1, 10);
        if (!installed) g_status = Status::Missing;
        else if (g_status == Status::Ready ? now - g_readAt > kExpires : g_status != Status::Waiting || g_failures >= kPatience)
            g_status = Status::Failed;
        g_nextAt = now + std::min(kRetry, kFirstRetry << (g_failures - 1));
    }
    for (Weather* w : g_open) app::Redraw(*w);
}

}

std::unique_ptr<Widget> MakeWeather() { return std::make_unique<Weather>(); }
