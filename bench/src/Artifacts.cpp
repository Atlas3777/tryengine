#include "Artifacts.hpp"

#include "engine/core/Assert.hpp"
#include "engine/platform/Directory.hpp"
#include "engine/resources/AssetRegistry.hpp"

namespace trybench {

namespace {

//! Десятичный uid — единственная форма, в которой раскладка называет файл. 0, если имя не
//! число: обход видит и каталоги, которые не uid, а кривое имя не должно регистрироваться.
uint64_t ParseUid(const eastl::string_view text) {
    if (text.empty() || text.size() > 20)
        return 0;
    uint64_t value = 0;
    for (const char c : text) {
        if (c < '0' || c > '9')
            return 0;
        value = value * 10 + static_cast<uint64_t>(c - '0');
    }
    return value;
}

//! Обход `<root>/runtime/<uid>/<file>`. Посетитель считает только те уровни, куда его
//! пустили: обходчик зовёт `OnDirectoryLeave` лишь для входа, на который ответили `true`,
//! поэтому подсчёт отказа сдвинул бы все уровни ниже.
struct ArtifactVisitor {
    tryengine::resources::AssetRegistry& registry;
    int depth = 0;
    uint64_t uid = 0;

    bool OnDirectoryEnter(const eastl::string_view full_path, const eastl::string_view name) {
        (void) full_path;
        if (depth == 0) {
            // `editor/` — документы редактора; рантайм не просит их по uid.
            if (name != "runtime")
                return false;
            depth = 1;
            return true;
        }
        if (depth == 1) {
            uid = ParseUid(name);
            if (uid == 0)
                return false;
            depth = 2;
            return true;
        }
        return false;
    }

    void OnDirectoryLeave() {
        if (depth == 2) {
            uid = 0;
            depth = 1;
        } else if (depth == 1) {
            depth = 0;
        }
    }

    void OnFile(const eastl::string_view full_path, const eastl::string_view name) {
        if (depth != 2 || uid == 0)
            return;
        const uint64_t id = name == "0" ? uid : ParseUid(name);
        if (id == 0)
            return;
        registry.RegisterLooseArtifact(id, eastl::string(full_path.data(), full_path.size()));
    }
};

//! Обход авторитетного корня: каждый не-sidecar файл становится известен реестру по своему
//! uid, который читает или заводит `RegisterAuthoritative` — тот же путь, что у редактора.
struct AuthoritativeVisitor {
    tryengine::resources::AssetRegistry& registry;

    bool OnDirectoryEnter(const eastl::string_view full_path, const eastl::string_view name) {
        (void) full_path;
        (void) name;
        return true;
    }

    void OnDirectoryLeave() {}

    void OnFile(const eastl::string_view full_path, const eastl::string_view name) {
        if (EndsWith(name, ".uid") || EndsWith(name, ".meta"))
            return;
        registry.RegisterAuthoritative(eastl::string_view(full_path.data(), full_path.size()));
    }

private:
    static bool EndsWith(const eastl::string_view text, const eastl::string_view suffix) {
        return text.size() >= suffix.size() &&
               eastl::string_view(text.data() + text.size() - suffix.size(), suffix.size()) == suffix;
    }
};

}  // namespace

void RegisterArtifactDir(tryengine::resources::AssetRegistry& registry, const eastl::string_view root) {
    ArtifactVisitor visitor{registry};
    tryengine::filesystem::Walk(root, visitor);
}

void RegisterAuthoritativeDir(tryengine::resources::AssetRegistry& registry, const eastl::string_view root) {
    AuthoritativeVisitor visitor{registry};
    tryengine::filesystem::Walk(root, visitor);
}

}  // namespace trybench
