@echo off
call "D:\BuildTools\VS2022\VC\Auxiliary\Build\vcvars64.bat" >nul
if errorlevel 1 exit /b 1
set "PATH=D:\BuildTools\Strata\cuda-13.0.2\bin;C:\Users\revar\AppData\Local\Programs\Python\Python313\Scripts;C:\Users\revar\AppData\Local\Programs\Python\Python313\Lib\site-packages\cmake\data\bin;%PATH%"
if not exist "D:\git\Strata-q4lite\build\build.ninja" (
  cmake -S "D:\git\Strata-q4lite\repo\engine" -B "D:\git\Strata-q4lite\build" -G Ninja ^
    -DCMAKE_BUILD_TYPE=Release ^
    -DCMAKE_CUDA_ARCHITECTURES=89 ^
    -DCMAKE_CUDA_COMPILER="D:/BuildTools/Strata/cuda-13.0.2/bin/nvcc.exe" ^
    -DSTRATA_GEOMETRY=q4_lite ^
    -DSTRATA_ENABLE_CUDA=ON ^
    -DSTRATA_PORTABLE=OFF ^
    -DSTRATA_BUILD_TESTS=OFF ^
    -DSTRATA_BUILD_HY4=OFF ^
    -DSTRATA_BUILD_INKLING=OFF ^
    -DSTRATA_BUILD_INKLING2=OFF ^
    -DSTRATA_BUILD_SPLIT=OFF ^
    -DSTRATA_WERROR=OFF
  if errorlevel 1 exit /b 1
)
ninja -C "D:\git\Strata-q4lite\build" strata
exit /b %errorlevel%
