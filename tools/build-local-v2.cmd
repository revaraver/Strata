@echo off
setlocal
set "ROOT=D:\git\Strata-v2"
call "D:\BuildTools\VS2022\VC\Auxiliary\Build\vcvars64.bat"
if errorlevel 1 exit /b 1
set "CUDA_PATH=D:\BuildTools\Strata\cuda-13.0.2"
set "CMAKE=C:\Users\revar\AppData\Local\Programs\Python\Python313\Scripts\cmake.exe"
set "PATH=%CUDA_PATH%\bin;C:\Users\revar\AppData\Local\Programs\Python\Python313\Scripts;%PATH%"

echo === [1/2] Configuring and building strata-vision (CUDA sm_89 + Form-B SVE2 VIDF) ===
"%CMAKE%" -S "%ROOT%\terminal\tools\vision" -B "%ROOT%\build-vision-v2" -G Ninja -DCMAKE_BUILD_TYPE=Release -DSTRATA_VISION_CUDA=ON -DSTRATA_PORTABLE=ON -DCMAKE_CUDA_ARCHITECTURES=89 -DCUDAToolkit_ROOT="%CUDA_PATH%" -DCMAKE_CUDA_COMPILER="%CUDA_PATH%\bin\nvcc.exe"
if errorlevel 1 exit /b 1
"%CMAKE%" --build "%ROOT%\build-vision-v2" --target strata-vision --parallel 24
if errorlevel 1 exit /b 1

echo === [2/2] Configuring and building strata engine (CUDA sm_89 + device-park + Form-B SVE2) ===
"%CMAKE%" -S "%ROOT%\engine" -B "%ROOT%\build-engine-v2" -G Ninja -DCMAKE_BUILD_TYPE=Release -DSTRATA_ENABLE_CUDA=ON -DSTRATA_PORTABLE=ON -DSTRATA_NATIVE_EXPERTS=ON -DCMAKE_CUDA_ARCHITECTURES=89 -DSTRATA_BUILD_TESTS=OFF -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="%ROOT%\build-engine-v2\out" -DCUDAToolkit_ROOT="%CUDA_PATH%" -DCMAKE_CUDA_COMPILER="%CUDA_PATH%\bin\nvcc.exe"
if errorlevel 1 exit /b 1
"%CMAKE%" --build "%ROOT%\build-engine-v2" --target strata --parallel 24
if errorlevel 1 exit /b 1

echo === BUILD OK ===
echo   Vision: %ROOT%\build-vision-v2\bin\strata-vision.exe
echo   Engine: %ROOT%\build-engine-v2\out\strata.exe
exit /b 0
