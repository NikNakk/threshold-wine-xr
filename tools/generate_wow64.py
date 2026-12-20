#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Generate the i386 call layouts from the same declarations as the Wine PE build."""
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
header = (root / 'wineopenxr.h').read_text()
calls = (root / 'loader_thunks.h').read_text()
loader = (root / 'loader_thunks.c').read_text()
decls = dict(re.findall(r'typedef struct (Xr\w+)\n\{\n(.*?)\n\} \1;', header, re.S))
params = dict(re.findall(r'struct (xr\w+)_params\n\{\n(.*?)\n\};', calls, re.S))
unsupported = re.compile('Vulkan|Metal|Foveation|SwapchainState|UpdateSwapchain')
manual = {'xrCreateInstance','xrCreateSession','xrDestroySession','xrCreateSwapchain','xrDestroySwapchain',
          'xrEnumerateSwapchainImages','xrReleaseSwapchainImage','xrGetD3D11GraphicsRequirementsKHR'}
special = manual | {'xrCreateInstance','xrDestroyInstance','xrPollEvent','xrEndFrame',
                    'xrEnumerateInstanceExtensionProperties','xrApplyHapticFeedback'}
native = []
pe = []

def fields(body):
    for line in body.splitlines():
        match = re.fullmatch(r'(.+?)(\w+)(\[.*\])?;', line.strip().replace('WINE_XR_ALIGN(8) ', ''))
        if not match:
            raise ValueError(line)
        typ, name, size = match.groups()
        yield typ.strip(), name, size or ''

def mirror(name, body):
    native.append(f'typedef struct {{')
    for typ, key, size in fields(body):
        native.append(f'    {"uint32_t" if "*" in typ else typ} {key}{size};')
    native.append(f'}} win32_{name};')

# Win32 OpenXR handles are uint64_t, even for dispatchable objects. Only
# pointer fields shrink. Never pass an array of typed headers straight through.
types = {'XrCompositionLayerDepthInfoKHR','XrCompositionLayerProjection','XrCompositionLayerProjectionView','XrCompositionLayerQuad',
         'XrSpaceVelocity','XrHapticVibration'}
for name, body in params.items():
    if unsupported.search(name):
        continue
    for typ, key, size in fields(body):
        t = typ.replace('const ', '').rstrip(' *')
        if '*' in typ and t in decls and '*next;' in decls[t]:
            types.add(t)
for t in sorted(types):
    mirror(t, decls[t])
    for direction in ('read', 'write'):
        a, b = (t, 'win32_'+t) if direction == 'read' else ('win32_'+t, t)
        native.append(f'static inline void {direction}_{t}({a} *to, const {b} *from) {{')
        for typ, key, size in fields(decls[t]):
            if '*' in typ:
                if direction == 'read':
                    value = 'NULL' if key == 'next' else f'ptr32(from->{key})'
                    native.append(f'    to->{key} = {value};')
            elif size:
                native.append(f'    memcpy(to->{key}, from->{key}, sizeof(to->{key}));')
            else:
                native.append(f'    to->{key} = from->{key};')
        native.append('}')
for name, body in params.items():
    if not unsupported.search(name):
        mirror(name+'_params', body)
native.append('#include "wow64_special.h"')
for name, body in params.items():
    if unsupported.search(name) or name in special:
        continue
    native += [f'static NTSTATUS wow_{name}(void *args) {{',
               f'    win32_{name}_params *w = args;', f'    struct {name}_params p = {{0}};']
    after = []
    for typ, key, size in fields(body):
        if key == 'result':
            continue
        t = typ.replace('const ', '').rstrip(' *')
        if '*' not in typ:
            native.append(f'    p.{key} = w->{key};')
        elif t not in types:
            native.append(f'    p.{key} = ptr32(w->{key});')
        else:
            if key == 'views':
                native += [f'    win32_{t} *out = ptr32(w->views);',
                           '    uint32_t cap = w->viewCapacityInput;',
                           '    if (cap > 1024 || (cap && !out)) return invalid(&w->result);',
                           f'    {t} *views = cap ? calloc(cap, sizeof(*views)) : NULL;',
                           '    if (cap && !views) { w->result = XR_ERROR_OUT_OF_MEMORY; return 0; }',
                           f'    for (unsigned i=0; i<cap; ++i) read_{t}(views+i, out+i);',
                           '    p.views = views;']
                after += ['    if (p.result == XR_SUCCESS && p.viewCountOutput)',
                          '        for (unsigned i=0; i<cap && i<*p.viewCountOutput; ++i)',
                          f'            write_{t}(out+i, views+i);', '    free(views);']
                continue
            native += [f'    win32_{t} *w_{key} = ptr32(w->{key});', f'    {t} n_{key} = {{0}};',
                       f'    if (w_{key}) {{ read_{t}(&n_{key}, w_{key}); p.{key} = &n_{key}; }}']
            if t == 'XrSpaceLocation':
                native += ['    XrSpaceVelocity velocity = {XR_TYPE_SPACE_VELOCITY};',
                           '    win32_XrSpaceVelocity *v = w_location ? ptr32(w_location->next) : NULL;',
                           '    if (v && v->type == XR_TYPE_SPACE_VELOCITY) n_location.next = &velocity;']
                after.append('    if (n_location.next && XR_SUCCEEDED(p.result)) write_XrSpaceVelocity(v, &velocity);')
            if not typ.startswith('const '):
                after.append(f'    if (w_{key} && XR_SUCCEEDED(p.result)) write_{t}(w_{key}, &n_{key});')
    native += [f'    NTSTATUS status = __wine_unix_call_funcs[unix_{name}](&p);',
               *after, '    w->result = p.result;', '    return status;', '}']

native += ['const unixlib_entry_t __wine_unix_call_wow64_funcs[unix_count] = {',
           '    [unix_mw_vulkan_native] = wow_vulkan_native,', '    [unix_init] = init_openxr,', '    [unix_is_available_instance_function] = wow_available,']
for name in params:
    if not unsupported.search(name):
        native.append(f'    [unix_{name}] = wow_{name},')
native.append('};')
(root / 'wow64_generated.h').write_text('\n'.join(native)+'\n')

# Emit stdcall PE entry points directly from the generated prototypes.
for name, args in re.findall(r'XrResult XRAPI_CALL (xr\w+)\(([^;]*)\);', header):
    if name not in params or unsupported.search(name) or name in manual:
        continue
    names = [re.search(r'(\w+)(?:\[\])?$', arg).group(1) for arg in args.split(',')]
    pe += [f'XrResult WINAPI {name}({args}) {{',
           f'    struct {name}_params p = {{ {", ".join(names)} }};',
           f'    return UNIX_CALL({name}, &p) ? XR_ERROR_RUNTIME_FAILURE : p.result;', '}']
table = loader[loader.index('static const struct openxr_func'):]
pe += [line for line in table.splitlines() if not unsupported.search(line) or re.search(r'xrGetVulkan(?:GraphicsDevice|GraphicsRequirements|DeviceExtensions|InstanceExtensions)KHR', line)]
(root / 'wow64_loader.c').write_text('#include "openxr_loader.h"\nWINE_DEFAULT_DEBUG_CHANNEL(openxr);\n'+'\n'.join(pe)+'\n')
