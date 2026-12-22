# Base64 Image Test

## Test 1: Small Red Pixel (1x1)
![Red Pixel](data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP4z8DwHwAFAAH/VscvDQAAAABJRU5ErkJggg==)

## Test 2: Base64 with Alt Text
![This should show a red pixel](data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP4z8DwHwAFAAH/VscvDQAAAABJRU5ErkJggg==)

## Test 3: HTML img tag with Base64
<img src="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP4z8DwHwAFAAH/VscvDQAAAABJRU5ErkJggg==" alt="HTML Red Pixel">

## Expected Result
All three images above should display as tiny solid red pixels (1x1 RGBA(255,0,0,255) PNG).
