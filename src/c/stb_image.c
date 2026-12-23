// stb_image, from the Aura3D-Team fork (corrupt-image fixes on top of upstream). Images come from memory: the app
// reads its files, so stb never touches the file system.
#define STB_IMAGE_IMPLEMENTATION
#define STBI_NO_STDIO
#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
#define STBI_ONLY_TGA
#define STBI_ONLY_BMP
#define STBI_ONLY_HDR
#include "stb_image.h"
