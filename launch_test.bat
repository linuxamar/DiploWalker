@echo off
rem ------------------------------------------------------------
rem launch_test.bat
rem Reconstruit l'image Docker et lance les tests dans le conteneur
rem ------------------------------------------------------------

rem Determiner le repertoire racine du projet (le repertoire contenant ce .bat)
set "PROJECT_ROOT=%~dp0"
rem Supprimer le backslash final eventuel
if "%PROJECT_ROOT:~-1%"=="\" set "PROJECT_ROOT=%PROJECT_ROOT:~0,-1%"

rem Se placer dans le repertoire racine du projet
pushd "%PROJECT_ROOT%"

echo Building the test image (diplowalker-tests)...
echo.
echo IMPORTANT: Ce build necessite Docker Desktop sur Windows avec le mode
echo "Windows containers" active. Un demon Docker Linux (podman machine,
echo Docker Desktop Linux) ne peut PAS construire cette image Windows.
echo.

docker build -t diplowalker-tests -f Docker\Dockerfile .
if errorlevel 1 (
    echo.
    echo Erreur lors de la construction de l'image.
    echo Verifiez que Docker Desktop est en mode "Windows containers".
    echo Sur Windows : Docker Desktop > Settings > General > "Use Windows containers"
    popd
    exit /b 1
)

echo Running the test suite inside the container...
REM -v "%PROJECT_ROOT%:C:/workspaces/DiploWalker"
docker run --rm  diplowalker-tests
if errorlevel 1 (
    echo Erreur lors de l'execution des tests.
    popd
    exit /b 1
)

popd
exit /b 0
