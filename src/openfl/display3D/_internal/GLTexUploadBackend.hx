package openfl.display3D._internal;

#if (cpp && (windows || mac || linux) && !android && !ios && !tvos && !winrt && !rpi && lime_opengl && lime_cffi && !cppia && haxe_ver >= 4.3)
import haxe.Int64;
import lime._internal.backend.native.NativeOpenGLRenderContext;
import lime._internal.backend.native.NativeWindow;
import lime.graphics.Image;
import lime.graphics.ImageBuffer;
import lime.graphics.RenderContext;
import lime.graphics.opengl.GLBuffer;
import lime.graphics.opengl.GLSharedContext;
import lime.graphics.opengl.GLSync;
import lime.graphics.opengl.GLTexture;
import lime.math.Rectangle;
import lime.ui.Window;
import lime.utils.DataPointer;
import lime.utils.UInt16Array;
import lime.utils.UInt8Array;
import openfl.display.BitmapData;
import openfl.display3D.Context3D;
import openfl.display3D.Context3DBufferUsage;
import openfl.display3D.IndexBuffer3D;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadBackendError;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadHandle;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadStep;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadTask;
import openfl.display3D.textures.RectangleTexture;
import openfl.display3D.textures.TextureBase;
import sys.thread.Mutex;

/** Uploads image chunks through a reusable PBO and publishes them on the render thread. **/
@:access(openfl.display.BitmapData)
@:access(openfl.display3D.Context3D)
@:access(openfl.display3D.IndexBuffer3D)
@:access(openfl.display3D.textures.RectangleTexture)
@:access(openfl.display3D.textures.TextureBase)
@:noCompletion class GLTexUploadBackend implements TextureUploadBackend
{
	private static inline var __PBO_SIZE:Int = 4 * 1024 * 1024;

	private var __context:Context3D;
	private var __window:Window;
	private var __renderContext:RenderContext;
	private var __gl:NativeOpenGLRenderContext;
	private var __shared:GLSharedContext;
	private var __supportsImmutableStorage:Bool;
	private var __maxTextureSize:Int;
	private var __fence:GLFenceSync;
	private var __fenceError:Dynamic;
	private var __buffer:GLBufferObject;

	public static function create(context:Context3D, window:Window):TextureUploadBackend
	{
		var backend:TextureUploadBackend = null;
		__withWindowContext(window, () ->
		{
			var shared = GLSharedContext.create(window);
			if (shared == null) throw "Asynchronous OpenGL texture upload requires a shared context";
			try
			{
				backend = new GLTexUploadBackend(context, window, shared);
			}
			catch (error:Dynamic)
			{
				shared.dispose();
				throw error;
			}
		});
		return backend;
	}

	/** Run main-thread GL work with this window's context and restore Lime's context. **/
	private static function __withWindowContext(window:Window, action:Void->Void):Void
	{
		var application = window.application;
		@:privateAccess window.__backend.contextMakeCurrent();
		var error:Dynamic = null;
		try
			action()
		catch (exception:Dynamic)
		{
			error = exception;
		}
		@:privateAccess NativeWindow.restoreCurrentContext(application, null);
		if (error != null) throw error;
	}

	public function new(context:Context3D, window:Window, shared:GLSharedContext)
	{
		__context = context;
		__window = window;
		__renderContext = context.__context;
		__gl = context.__context.gl;
		__shared = shared;
		var extensions:Array<String> = [];
		if (__gl.version >= 3.0)
		{
			var count = __gl.getInteger(0x821D); // GL_NUM_EXTENSIONS
			for (i in 0...count)
			{
				var name = __gl.getStringi(__gl.EXTENSIONS, i);
				if (name != null) extensions.push(StringTools.startsWith(name, "GL_") ? name.substr(3) : name);
			}
		}
		else
			extensions = __gl.getSupportedExtensions();
		if (extensions == null) extensions = [];
		var hasPBO = __gl.version >= 2.1
			|| extensions.indexOf("ARB_pixel_buffer_object") >= 0
			|| extensions.indexOf("EXT_pixel_buffer_object") >= 0;
		var hasMap = __gl.version >= 3.0 || extensions.indexOf("ARB_map_buffer_range") >= 0;
		var hasCopy = __gl.version >= 3.1 || extensions.indexOf("ARB_copy_buffer") >= 0;
		var hasSync = __gl.version >= 3.2 || extensions.indexOf("ARB_sync") >= 0;
		if (!hasPBO || !hasMap || !hasCopy || !hasSync) throw "Asynchronous OpenGL texture upload requires PBOs, buffer mapping, buffer copy and sync objects";
		__supportsImmutableStorage = __gl.version >= 4.2 || extensions.indexOf("ARB_texture_storage") >= 0;
		__maxTextureSize = __gl.getInteger(__gl.MAX_TEXTURE_SIZE);
		// Initialize shared texture-format metadata on the render thread before
		// constructing a RectangleTexture on the worker.
		TextureBase.__initFormats(context);
		__fence = new GLFenceSync(__gl);
		__window.application.onUpdate.add(__onUpdate, false, 1100);
	}

	public function prepare(bitmap:BitmapData, image:Image):TextureUploadHandle
	{
		if (image.format != RGBA32 && image.format != BGRA32 && image.format != ARGB32) throw "Unsupported bitmap pixel format";
		if (image.width > __maxTextureSize || image.height > __maxTextureSize) throw "Bitmap exceeds the maximum texture size";
		if (image.width * 1.0 * image.height * 4 > 0x7FFFFFFF) throw "Bitmap pixel buffer is too large";
		if (image.offsetX < 0
			|| image.offsetY < 0
			|| image.offsetX + image.width > image.buffer.width
			|| image.offsetY + image.height > image.buffer.height
			|| image.buffer.width * 1.0 * image.buffer.height * 4 > image.buffer.data.byteLength)
		{
			throw "Bitmap pixel buffer is too small";
		}
		if (bitmap.__surface != null) bitmap.__surface.flush();
		var existing = __hasCurrentTexture(bitmap, image)
			&& Std.isOfType(bitmap.__texture, RectangleTexture)
			&& bitmap.__texture.__width == image.width
			&& bitmap.__texture.__height == image.height;
		var upload = new SharedPBOUploadHandle(this, image, !existing, bitmap.__texture, bitmap.__textureContext);
		if (existing) upload.texture = bitmap.__texture.__textureID;

		return upload;
	}

	public function advance(bitmap:BitmapData, image:Image, handle:TextureUploadHandle, finishedTask:TextureUploadTask):TextureUploadStep
	{
		var upload:SharedPBOUploadHandle = cast handle;
		if (__fenceError != null) throw __fenceError;
		if (finishedTask != null)
		{
			if (finishedTask != upload) throw "Unexpected texture upload task";
			upload.submitted = true;
			return WAIT;
		}
		if (!upload.submitted) return WORK(upload);
		if (!upload.ready) return WAIT;
		return COMPLETE;
	}

	/** Poll OpenGL fences on the main thread, before the generic queue advances. **/
	private function __onUpdate(deltaTime:Int):Void
	{
		if (__window.context != __renderContext || __context.__context != __renderContext) return;
		if (__fenceError != null) return;
		try
			__withWindowContext(__window, () -> __fence.runCallbacks())
		catch (error:Dynamic)
		{
			__fenceError = error;
		}
	}

	public function complete(bitmap:BitmapData, image:Image, handle:TextureUploadHandle):Void
	{
		__withWindowContext(__window, () -> __complete(bitmap, image, handle));
	}

	private function __complete(bitmap:BitmapData, image:Image, handle:TextureUploadHandle):Void
	{
		var upload:SharedPBOUploadHandle = cast handle;
		if (!upload.submitted || !upload.ready) throw "Texture upload is not ready for completion";
		var alreadyCurrent = __hasCurrentTexture(bitmap, image);
		if (!upload.needsTexture
			&& (bitmap.__texture != upload.previousTexture
				|| bitmap.__textureContext != upload.previousContext
				|| bitmap.__texture == null
				|| bitmap.__texture.__textureID != upload.texture)) throw "BitmapData's texture changed during asynchronous upload";
		if (!alreadyCurrent
			&& (!upload.needsTexture
				|| upload.texture == null
				|| bitmap.__texture != upload.previousTexture
				|| bitmap.__textureContext != upload.previousContext)) throw "BitmapData's texture changed during asynchronous upload";
		if (upload.preparedIndex == null) throw "The worker did not prepare an OpenFL index buffer";

		if (bitmap.__indexBuffer != null && bitmap.__indexBufferContext == __context.__context && bitmap.__indexBufferGrid == null)
		{
			__gl.deleteBuffer(upload.indexBuffer);
		}
		else
		{
			var index = upload.preparedIndex;
			index.__memoryUsage = index.__numIndices * 2;
			__context.__changeMemoryUsage(index.__memoryUsage);
			bitmap.__indexBuffer = index;
			bitmap.__indexBufferContext = __context.__context;
			bitmap.__indexBufferGrid = null;
			bitmap.__indexBufferData = upload.indexData;
		}

		upload.indexBuffer = null;
		upload.preparedIndex = null;

		if (alreadyCurrent)
		{
			if (upload.needsTexture && upload.texture != null) __gl.deleteTexture(upload.texture);
		}
		else
		{
			var texture = upload.preparedTexture;
			if (texture == null) throw "The worker did not prepare an OpenFL texture";
			upload.preparedTexture = null;
			upload.texture = null;
			texture.__setLevelMemory(0, image.width * image.height * 4);
			// Rebind the shared object in this context without disturbing renderer state.
			var previousTexture:GLTexture = cast __gl.getParameter(__gl.TEXTURE_BINDING_2D);
			__context.__bindGLTexture2D(texture.__textureID);
			__context.__bindGLTexture2D(previousTexture);

			bitmap.__texture = texture;
			bitmap.__textureContext = __context.__context;
			bitmap.__textureWidth = image.width;
			bitmap.__textureHeight = image.height;
			bitmap.__textureVersion = image.version;
		}

		__context.__bindGLElementArrayBuffer(bitmap.__indexBuffer.__id);

		upload.texture = null;
		upload.preparedTexture = null;
		upload.buffer = null;
		upload.indexData = null;
	}

	public function cancel(handle:TextureUploadHandle, contextAvailable:Bool):Void
	{
		if (contextAvailable) __withWindowContext(__window, () -> __cancel(handle, true));
		else
			__cancel(handle, false);
	}

	private function __cancel(handle:TextureUploadHandle, contextAvailable:Bool):Void
	{
		if (handle == null) return;
		var upload:SharedPBOUploadHandle = cast handle;
		upload.cancelAndWait();
		// A failed or canceled upload may have left the reusable PBO in an
		// unknown state. Drop it and allocate a fresh one for the next job.
		if (upload.buffer != null && upload.buffer == __buffer) __buffer = null;
		if (contextAvailable)
		{
			if (upload.buffer != null) upload.buffer.dispose();
			if (upload.indexBuffer != null) __gl.deleteBuffer(upload.indexBuffer);
			if (upload.needsTexture && upload.texture != null) __gl.deleteTexture(upload.texture);
		}
		__fence.dispose(contextAvailable);
		__fenceError = null;
		upload.buffer = null;

		upload.indexBuffer = null;
		upload.preparedIndex = null;
		upload.texture = null;
		upload.preparedTexture = null;
		upload.indexData = null;
	}

	public function dispose(contextAvailable:Bool):Void
	{
		if (contextAvailable) __withWindowContext(__window, () -> __dispose(true));
		else
			__dispose(false);
	}

	private function __dispose(contextAvailable:Bool):Void
	{
		__window.application.onUpdate.remove(__onUpdate);
		if (__fence != null) __fence.dispose(contextAvailable);
		if (contextAvailable && __buffer != null) __buffer.dispose();
		__buffer = null;
		if (__shared != null)
		{
			__shared.dispose();
			__shared = null;
		}
	}

	private function __hasCurrentTexture(bitmap:BitmapData, image:Image):Bool
	{
		return bitmap.__texture != null
			&& bitmap.__textureContext == __context.__context
			&& bitmap.__texture.__textureID != null
			&& bitmap.__textureVersion >= image.version;
	}

	/** Prepare only the rectangle that fits in the PBO. **/
	private function __getChunkPixels(image:Image, x:Int, y:Int, columns:Int, rows:Int, normalize:Bool):UInt8Array
	{
		if (normalize)
		{
			var bytes = image.getPixels(new Rectangle(x, y, columns, rows), RGBA32);
			if (bytes == null || bytes.length != columns * rows * 4) throw "Could not read bitmap pixels";
			var buffer = new ImageBuffer(new UInt8Array(bytes), columns, rows);
			buffer.transparent = image.transparent;
			var converted = new Image(buffer);
			if (converted.transparent) converted.premultiplied = true;
			return converted.data;
		}

		var rowBytes = columns * 4;
		var data = image.buffer.data;
		var start = (image.offsetY + y) * image.buffer.stride + (image.offsetX + x) * 4;
		if (rowBytes == image.buffer.stride) return data.subarray(start, start + rows * rowBytes);
		var pixels = new UInt8Array(rows * rowBytes);
		for (row in 0...rows)
		{
			var offset = start + row * image.buffer.stride;
			pixels.set(data.subarray(offset, offset + rowBytes), row * rowBytes);
		}
		return pixels;
	}

	/** Wait on the upload worker before reusing the PBO for another chunk. **/
	private function __waitForChunk():Void
	{
		var sync = __gl.fenceSync(__gl.SYNC_GPU_COMMANDS_COMPLETE, 0);
		if (sync == null) throw "Could not create an OpenGL chunk fence";
		var error:Dynamic = null;
		try
		{
			__gl.flush();
			var status:Int;
			do
			{
				status = __gl.clientWaitSync(sync, 0, Int64.ofInt(1000000));
			}
			while (status == __gl.TIMEOUT_EXPIRED);
			if (status != __gl.ALREADY_SIGNALED && status != __gl.CONDITION_SATISFIED) throw 'Could not wait for the OpenGL chunk fence: ${status}';
		}
		catch (exception:Dynamic)
		{
			error = exception;
		}
		__gl.deleteSync(sync);
		if (error != null) throw error;
	}

	/** Runs exclusively on the worker **/
	private function __uploadImage(image:Image, upload:SharedPBOUploadHandle):Void
	{
		var current = false;
		try
		{
			current = __shared.makeCurrent();
		}
		catch (_:Dynamic) {}
		if (!current) throw new TextureUploadBackendError("Could not make the shared OpenGL context current", true);
		var error:Dynamic = null;
		try
		{
			// Build bitmapdata index buffer data
			upload.indexData = BitmapData.__createDefaultIndexBufferData();
			upload.indexBuffer = __gl.createBuffer();
			if (upload.indexBuffer == null) throw "Could not create shared index buffer";
			__gl.bindBuffer(__gl.COPY_WRITE_BUFFER, upload.indexBuffer);
			__gl.bufferData(__gl.COPY_WRITE_BUFFER, upload.indexData.byteLength, upload.indexData, __gl.STATIC_DRAW);

			upload.preparedIndex = new IndexBuffer3D(__context, upload.indexData.length, Context3DBufferUsage.STATIC_DRAW, upload.indexBuffer, false);

			if (upload.needsTexture)
			{
				// Create texture
				upload.texture = __gl.createTexture();
				if (upload.texture == null) throw "Could not create shared texture";
				__gl.bindTexture(__gl.TEXTURE_2D, upload.texture);
				if (__supportsImmutableStorage) __gl.texStorage2D(__gl.TEXTURE_2D, 1, __gl.RGBA8, image.width, image.height);
				else
					__gl.texImage2D(__gl.TEXTURE_2D, 0, __gl.RGBA, image.width, image.height, 0, __gl.RGBA, __gl.UNSIGNED_BYTE, 0);
			}

			if (upload.needsTexture)
			{
				// The queue runs one job at a time, so the same bounded PBO can be
				// reused after the preceding job's completion fence has signaled.
				if (__buffer == null)
				{
					__buffer = new GLBufferObject(__gl, __gl.PIXEL_UNPACK_BUFFER);
					upload.buffer = __buffer;
					__buffer.allocate(__PBO_SIZE, __gl.STREAM_DRAW);
				}
				else
					upload.buffer = __buffer;

				var initError = __gl.getError();
				if (initError != __gl.NO_ERROR) throw 'Could not initialize the shared OpenGL upload: ${initError}';

				var normalize = image.format == ARGB32 || (image.transparent && !image.premultiplied);
				var format = !normalize && image.format == BGRA32 ? 0x80E1 : __gl.RGBA;
				__gl.pixelStorei(__gl.UNPACK_ALIGNMENT, 1);
				__gl.pixelStorei(__gl.UNPACK_ROW_LENGTH, 0);
				__gl.pixelStorei(__gl.UNPACK_SKIP_ROWS, 0);
				__gl.pixelStorei(__gl.UNPACK_SKIP_PIXELS, 0);
				var x = 0;
				while (x < image.width)
				{
					// Split exceptionally wide images horizontally too, keeping every
					// mapped region within the fixed PBO capacity.
					var columns = Std.int(Math.min(image.width - x, __PBO_SIZE / 4));
					var rowsPerChunk = Std.int(__PBO_SIZE / (columns * 4));
					var y = 0;
					while (y < image.height)
					{
						var rows = Std.int(Math.min(rowsPerChunk, image.height - y));
						var size = columns * rows * 4;
						var pixels = __getChunkPixels(image, x, y, columns, rows, normalize);
						var success = upload.buffer.map(0, size, 0x0002, buffer ->
						{
							DataPointer.copyFromArrayBufferView(buffer, pixels, size);
						});
						if (!success) throw 'Could not map the shared pixel buffer (GL error ${__gl.getError()})';
						__gl.bindTexture(__gl.TEXTURE_2D, upload.texture);
						upload.buffer.bind();
						__gl.texSubImage2DFromBuffer(__gl.TEXTURE_2D, 0, x, y, columns, rows, format, __gl.UNSIGNED_BYTE, 0);
						var chunkError = __gl.getError();
						if (chunkError != __gl.NO_ERROR) throw 'Shared OpenGL texture upload failed: ${chunkError}';
						y += rows;
						// The last chunk is covered by the existing completion fence.
						// Earlier chunks must finish before the PBO is mapped again.
						if (y < image.height || x + columns < image.width) __waitForChunk();
					}
					x += columns;
				}
				upload.buffer.unbind();
			}

			var glError = __gl.getError();
			if (glError != __gl.NO_ERROR) throw 'Shared OpenGL texture upload failed: ${glError}';
			if (upload.needsTexture)
			{
				upload.preparedTexture = new RectangleTexture(__context, image.width, image.height, "bgra", false, false, upload.texture);
				upload.preparedTexture.__immutableStorage = __supportsImmutableStorage;
			}
			__fence.insertFence(() -> return upload.ready = true);
		}
		catch (exception:Dynamic)
		{
			error = exception;
		}

		// A deleted shared object remains alive while another context has it bound.
		// Leave the helper context unbound so cancellation can release its resources.
		try
		{
			__gl.bindBuffer(__gl.PIXEL_UNPACK_BUFFER, null);
			__gl.bindBuffer(__gl.COPY_WRITE_BUFFER, null);
			__gl.bindTexture(__gl.TEXTURE_2D, null);
		}
		catch (unbindError:Dynamic)
		{
			if (error == null) error = unbindError;
		}
		var released = false;
		try
		{
			released = __shared.releaseCurrent();
		}
		catch (_:Dynamic) {}
		if (!released) error = new TextureUploadBackendError("Could not release the shared OpenGL context", true);
		if (error != null) throw error;
	}
}

private class SharedPBOUploadHandle implements TextureUploadHandle implements TextureUploadTask
{
	private var __backend:GLTexUploadBackend;
	private var __image:Image;
	private var __mutex:Mutex = new Mutex();
	private var __cancelled:Bool = false;

	public var needsTexture:Bool;
	public var previousTexture:TextureBase;
	public var previousContext:RenderContext;
	public var submitted:Bool = false;
	public var ready:Bool = false;
	public var texture:GLTexture;
	public var preparedTexture:RectangleTexture;
	public var buffer:GLBufferObject;
	public var indexBuffer:GLBuffer;
	public var preparedIndex:IndexBuffer3D;
	public var indexData:UInt16Array;

	public function new(backend:GLTexUploadBackend, image:Image, needsTexture:Bool, previousTexture:TextureBase, previousContext:RenderContext)
	{
		__backend = backend;
		__image = image;
		this.needsTexture = needsTexture;
		this.previousTexture = previousTexture;
		this.previousContext = previousContext;
	}

	public function execute():Void
	{
		__mutex.acquire();
		var error:Dynamic = null;
		try
		{
			if (!__cancelled) @:privateAccess __backend.__uploadImage(__image, this);
		}
		catch (exception:Dynamic)
		{
			error = exception;
		}
		__image = null;
		__backend = null;
		__mutex.release();
		if (error != null) throw error;
	}

	public function cancelAndWait():Void
	{
		__mutex.acquire();
		__cancelled = true;
		__image = null;
		__backend = null;
		__mutex.release();
	}
}
#end
