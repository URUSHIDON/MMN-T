# MangaMeeya Next

MangaMeeya Next is a Windows desktop image and archive viewer under active development. Its goal is to rebuild the feature set and interaction model of MangaMeeya v7.4b for modern 64-bit Windows environments, with Unicode path support and improved reliability.

The application is being developed independently. The original MangaMeeya is used as a behavioral and compatibility reference; its source code and decompiled implementation are not copied.

## Project status

This project is not yet a completed or stable release. Implemented features, known limitations, and verification status are tracked in:

- [Product specification](docs/specification.md)
- [Original feature parity matrix](docs/original-feature-matrix.md)
- [Manual test checklist](docs/manual-test-checklist.md)
- [Development workflow and quality rules](docs/development-workflow.md)

Feature implementation, automated CI verification, and Windows runtime verification are tracked as separate states. Do not assume a feature is fully verified solely because it is described in the specification.

## Requirements

- Windows 10/11 (WPF desktop application)
- .NET 10 SDK
- Visual Studio 2022 or later with the .NET desktop development workload (recommended)

The application targets `net10.0-windows`. The Susie bridge executables for x86 and x64 are built as part of the application build.

## Build

From the repository root on Windows:

```powershell
dotnet restore MangaMeeyaNext.csproj
dotnet build MangaMeeyaNext.csproj --configuration Release --no-restore
```

The Release output is created under:

```text
bin/Release/net10.0-windows/
```

## Automated tests

Run the application's test harness on Windows:

```powershell
dotnet run --project MangaMeeyaNext.Tests/MangaMeeyaNext.Tests.csproj --configuration Release
```

Some integration checks require the x86/x64 Susie bridge and test plugin environment configured by the CI workflow. See [the Windows workflow](.github/workflows/windows-build.yml) for the complete CI validation sequence.

## Development

Before making changes, read [AGENTS.md](AGENTS.md) and [docs/development-workflow.md](docs/development-workflow.md). Changes should include relevant automated tests and documentation updates. Windows-only manual checks are reserved for behavior that cannot be reliably automated and must be recorded in the manual test checklist.

## License and third-party components

No project license has been selected or included yet. Until a license is added, the repository contents remain subject to applicable default copyright rules; public visibility alone does not grant permission to reuse, modify, or redistribute the project.

Third-party dependencies retain their own licenses and terms. Review those terms before redistribution.
