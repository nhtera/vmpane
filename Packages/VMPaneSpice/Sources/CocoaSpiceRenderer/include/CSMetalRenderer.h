//
// Copyright © 2022 osy. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

@import MetalKit;
@import CoreGraphics;

@protocol CSRenderSource;
@protocol CSRenderer;

NS_ASSUME_NONNULL_BEGIN

/// Simple platform independent renderer for CocoaSpice
@interface CSMetalRenderer : NSObject<MTKViewDelegate, CSRenderer>

/// Create a new renderer for a MTKView
/// @param mtkView The MetalKit View
- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)mtkView;

/// VMPane: create a renderer that submits on `commandQueue` (nil: a queue of its own). Renderers of one display that
/// share the queue draw only after the texture copy committed before them (Metal runs one queue's buffers in order),
/// so none draws a frame the copy has not finished.
/// @param mtkView The MetalKit View
/// @param commandQueue The queue to share, or nil
- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)mtkView commandQueue:(nullable id<MTLCommandQueue>)commandQueue;

/// Modify upscaler and downscaler settings
/// @param upscaler Upscaler to use
/// @param downscaler Downscaler to use
- (void)changeUpscaler:(MTLSamplerMinMagFilter)upscaler downscaler:(MTLSamplerMinMagFilter)downscaler;

/// VMPane: the parts of the view (drawable pixels, origin top left, CGRects in NSValues) a draw updates; the rest keeps
/// what it showed (the last frame stays in a texture of the renderer's, copied to each drawable, so the view's
/// `framebufferOnly` must be NO). nil: the whole view, straight to the drawable, as before. Main thread only.
@property (nonatomic, nullable, copy) NSArray<NSValue *> *drawRects;

@end

NS_ASSUME_NONNULL_END
