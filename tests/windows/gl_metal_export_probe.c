/* Renders a known colour into a GL texture through Mesa's Zink and asks for its MTLTexture
 * (wglExportMetalTextureMWXR). With TXR_LAYER_DEBUG=1 the layer prints the centre pixel
 * of the texture it exported: 0xffbf8040 for this clear. See docs/vulkan-runner-independent.md. */
#include <windows.h>
#include <GL/gl.h>
#include <stdio.h>
#include <stdint.h>
struct metal_texture { uint64_t mtl_texture; uint32_t dxgi_format, width, height, levels, samples; };
typedef int (*export_fn)(unsigned, struct metal_texture *);
typedef void (*gen_fn)(GLsizei, GLuint *);
typedef void (*bind_fn)(GLenum, GLuint);
typedef void (*tex_fn)(GLenum, GLenum, GLenum, GLuint, GLint);
typedef GLenum (*status_fn)(GLenum);
#define GL_FRAMEBUFFER 0x8D40
#define GL_COLOR_ATTACHMENT0 0x8CE0
#define GL_FRAMEBUFFER_COMPLETE 0x8CD5
int main(void)
{
    HWND w = CreateWindowA("STATIC", "glexport", WS_POPUP, 0, 0, 16, 16, NULL, NULL, NULL, NULL);
    HDC dc = GetDC(w);
    PIXELFORMATDESCRIPTOR pfd = {sizeof(pfd), 1, PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER, PFD_TYPE_RGBA, 32};
    SetPixelFormat(dc, ChoosePixelFormat(dc, &pfd), &pfd);
    HGLRC rc = wglCreateContext(dc);
    if (!rc || !wglMakeCurrent(dc, rc)) { printf("no GL context\n"); return 1; }
    printf("GL_RENDERER %s\nGL_VERSION %s\n", glGetString(GL_RENDERER), glGetString(GL_VERSION));
    gen_fn gen_fb = (gen_fn)wglGetProcAddress("glGenFramebuffers");
    bind_fn bind_fb = (bind_fn)wglGetProcAddress("glBindFramebuffer");
    tex_fn fb_tex = (tex_fn)wglGetProcAddress("glFramebufferTexture2D");
    status_fn status = (status_fn)wglGetProcAddress("glCheckFramebufferStatus");
    export_fn export_metal = (export_fn)wglGetProcAddress("wglExportMetalTextureMWXR");
    printf("wglExportMetalTextureMWXR %s\n", export_metal ? "found" : "missing");
    if (!gen_fb || !export_metal) return 2;
    GLuint tex, fb;
    glGenTextures(1, &tex); glBindTexture(GL_TEXTURE_2D, tex);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 1024, 512, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    gen_fb(1, &fb); bind_fb(GL_FRAMEBUFFER, fb); fb_tex(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    printf("framebuffer %s\n", status(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE ? "complete" : "incomplete");
    glViewport(0, 0, 1024, 512);
    glClearColor(0.25f, 0.5f, 0.75f, 1.0f); glClear(GL_COLOR_BUFFER_BIT);
    glFinish();
    struct metal_texture m = {0};
    int ok = export_metal(tex, &m);
    printf("export %d mtl_texture=0x%llx dxgi_format=%u %ux%u levels=%u samples=%u\n", ok,
           (unsigned long long)m.mtl_texture, m.dxgi_format, m.width, m.height, m.levels, m.samples);
    return ok && m.mtl_texture ? 0 : 3;
}
