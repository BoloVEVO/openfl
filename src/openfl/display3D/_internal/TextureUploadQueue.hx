package openfl.display3D._internal;

#if !flash
import openfl.display.BitmapData;
import openfl.display3D.Context3D;
import openfl.utils.Future;
import openfl.utils.Promise;
#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
import haxe.ds.ObjectMap;
import lime.app.Application;
import lime.graphics.Image;
import lime.graphics.ImageBuffer;
import lime.graphics.RenderContext;
import lime.system.ThreadPool;
import lime.system.WorkOutput.ThreadMode;
import lime.system.WorkOutput;
import lime.ui.Window;
import lime.utils.UInt8Array;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadBackendError;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadHandle;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadStep;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadTask;
#end

@:access(openfl.display.BitmapData)
@:access(openfl.display.Stage)
@:access(openfl.display3D.Context3D)
@:noCompletion class TextureUploadQueue
{
	#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
	private static var __queues:ObjectMap<Context3D, TextureUploadQueue> = new ObjectMap();

	private var __context:Context3D;
	private var __renderContext:RenderContext;
	private var __window:Window;
	private var __application:Application;
	private var __backend:TextureUploadBackend;
	private var __pool:ThreadPool;
	private var __task:TextureUploadTask;
	private var __taskDone:Bool = false;
	private var __taskError:Dynamic;
	private var __jobs:Array<TextureUploadJob> = [];
	private var __active:TextureUploadJob;
	private var __closed:Bool = false;

	private function new(context:Context3D)
	{
		__context = context;
		__renderContext = context.__context;
		__window = context.__stage.window;
		__application = __window.application;
		__application.onUpdate.add(__onUpdate, false, 1000);
		__window.onRenderContextLost.add(__onContextLost);
		__window.onClose.add(__onWindowClose);
	}
	#end

	public static function upload(source:BitmapData, context:Context3D):Future<BitmapData>
	{
		#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
		if (context == null
			|| context.__stage == null
			|| context.__context == null
			|| context.__stage.window == null
			|| context.__stage.window.context != context.__context)
		{
			return cast Future.withError("An active Context3D is required");
		}
		if (source == null
			|| !source.readable
			|| source.image == null
			|| source.image.buffer == null
			|| source.image.buffer.data == null
			|| source.image.buffer.bitsPerPixel != 32
			|| source.width <= 0
			|| source.height <= 0
			|| source.image.width != source.width
			|| source.image.height != source.height)
		{
			return cast Future.withError("A readable 32-bit bitmap with pixel data is required");
		}

		var queue = __queues.get(context);
		if (queue == null)
		{
			queue = new TextureUploadQueue(context);
			__queues.set(context, queue);
		}
		var promise = new Promise<BitmapData>();
		queue.__jobs.push(new TextureUploadJob(source, promise));
		return promise.future;
		#else
		return cast Future.withError("Asynchronous texture upload requires lime Threads and the renderer to have its async texture upload backend");
		#end
	}

	#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
	private function __onUpdate(deltaTime:Int):Void
	{
		if (__closed) return;
		if (__context.__context != __renderContext || __window.context != __renderContext)
		{
			__stop("The rendering context changed during texture upload");
			return;
		}
		if (__active == null && __jobs.length == 0) return;
		__processUpdate();
	}

	private function __processUpdate():Void
	{
		if (__backend == null)
		{
			try
			{
				__backend = TextureUploadBackendFactory.create(__context, __window);
				__pool = new ThreadPool(1, 1, MULTI_THREADED);
				__pool.onComplete.add(__onTaskComplete);
				__pool.onUncaughtError.add(__onTaskError);
			}
			catch (error:Dynamic)
			{
				__stop('Could not start the texture upload backend: ${error}', true);
				return;
			}
		}

		if (__active == null)
		{
			if (__jobs.length == 0) return;
			var job = __jobs.shift();
			try
			{
				if (!__isSourceCurrent(job)) throw "BitmapData was modified or disposed during texture upload";
				job.handle = __backend.prepare(job.source, job.image);
				if (job.handle == null) throw "The texture upload backend did not prepare an upload";
				__active = job;
			}
			catch (error:Dynamic)
			{
				if (job.handle != null) __backend.cancel(job.handle, true);
				if (__isFatal(error)) __stop("The texture upload backend cannot process further uploads", true);
				var promise = job.promise;
				job.release();
				promise.error(error);
			}
			return;
		}

		var job = __active;
		var completedSource:BitmapData = null;
		var completedPromise:Promise<BitmapData> = null;
		try
		{
			var finishedTask:TextureUploadTask = null;
			if (__task != null)
			{
				if (!__taskDone) return;
				finishedTask = __task;
				var error = __taskError;
				__task = null;
				__taskDone = false;
				__taskError = null;
				if (error != null) throw error;
			}
			if (!__isSourceCurrent(job)) throw "BitmapData was modified or disposed during texture upload";
			var step = __backend.advance(job.source, job.image, job.handle, finishedTask);
			if (step == null) throw "The texture upload backend did not return a progress step";
			switch (step)
			{
				case WAIT:
					return;
				case WORK(task):
					if (task == null) throw "The texture upload backend requested an invalid task";
					__task = task;
					__taskDone = false;
					__taskError = null;
					__pool.run(__runTask, __task, MULTI_THREADED);
					return;
				case COMPLETE:
			}
			__backend.complete(job.source, job.image, job.handle);
			__active = null;
			completedSource = job.source;
			completedPromise = job.promise;
			job.release();
		}
		catch (error:Dynamic)
		{
			__active = null;
			if (__task != null)
			{
				__task.cancelAndWait();
				__task = null;
			}
			__backend.cancel(job.handle, true);
			var fallback = Std.isOfType(error, TextureUploadBackendError) ? (cast error : TextureUploadBackendError).fallback : null;
			if (fallback != null)
			{
				try
				{
					__backend.dispose(true);
					__backend = null;
					job.handle = null;
					if (!__isSourceCurrent(job)) throw "BitmapData was modified or disposed during texture upload";
					__backend = fallback();
					if (__backend == null) throw "The fallback texture upload backend is unavailable";
					job.handle = __backend.prepare(job.source, job.image);
					if (job.handle == null) throw "The fallback texture upload backend did not prepare an upload";
					__active = job;
					return;
				}
				catch (fallbackError:Dynamic)
				{
					error = fallbackError;
					if (__backend != null && job.handle != null) __backend.cancel(job.handle, true);
					__stop("Could not initialize the fallback texture upload backend", true);
				}
			}
			if (__isFatal(error)) __stop("The texture upload backend cannot process further uploads", true);
			var promise = job.promise;
			job.release();
			promise.error(error);
			return;
		}
		// User callbacks can throw or enqueue more work; the current job has
		// already been released and must not be canceled if a callback throws.
		completedPromise.complete(completedSource);
	}

	private static function __runTask(state:Dynamic, output:WorkOutput):Void
	{
		var task:TextureUploadTask = cast state;
		var error:Dynamic = null;
		try
		{
			if (ThreadPool.isMainThread()) throw "Texture upload task requires a background thread";
			task.execute();
		}
		catch (exception:Dynamic)
		{
			error = exception;
		}
		output.sendComplete({task: task, error: error});
	}

	private function __onTaskComplete(result:Dynamic):Void
	{
		if (!__closed && __task != null && result.task == __task)
		{
			__taskError = result.error;
			__taskDone = true;
		}
	}

	private function __onTaskError(error:haxe.Exception):Void
	{
		if (!__closed && __task != null && __pool.activeJob != null && __pool.activeJob.state == __task)
		{
			__taskError = error;
			__taskDone = true;
		}
	}

	private static function __isFatal(error:Dynamic):Bool
	{
		return Std.isOfType(error, TextureUploadBackendError) && (cast error : TextureUploadBackendError).fatal;
	}

	private static function __isSourceCurrent(job:TextureUploadJob):Bool
	{
		var bitmap = job.source;
		var image = job.image;
		return bitmap.__isValid
			&& bitmap.readable
			&& bitmap.image == image
			&& image.buffer == job.buffer
			&& image.buffer.data == job.pixels
			&& image.buffer.width == job.bufferWidth
			&& image.buffer.height == job.bufferHeight
			&& image.buffer.bitsPerPixel == 32
			&& image.version == job.version
			&& bitmap.width == job.width
			&& bitmap.height == job.height
			&& image.width == job.width
			&& image.height == job.height
			&& image.offsetX == job.offsetX
			&& image.offsetY == job.offsetY
			&& image.format == job.format
			&& image.premultiplied == job.premultiplied
			&& image.transparent == job.transparent;
	}

	private function __onContextLost():Void
	{
		__stop("The rendering context was lost during texture upload");
	}

	private function __onWindowClose():Void
	{
		__stop("The window closed during texture upload");
	}

	private function __stop(reason:String, contextAvailable:Bool = false):Void
	{
		if (__closed) return;
		__closed = true;
		__queues.remove(__context);
		__application.onUpdate.remove(__onUpdate);
		__window.onRenderContextLost.remove(__onContextLost);
		__window.onClose.remove(__onWindowClose);
		// Wait for any active worker before releasing backend-owned resources.
		if (__task != null)
		{
			__task.cancelAndWait();
			__task = null;
		}
		if (__pool != null)
		{
			__pool.onComplete.remove(__onTaskComplete);
			__pool.onUncaughtError.remove(__onTaskError);
			__pool.minThreads = 0;
			__pool.cancel();
			__pool = null;
		}
		var active = __active;
		__active = null;
		var jobs = __jobs;
		__jobs = [];
		if (__backend != null)
		{
			if (active != null && active.handle != null) __backend.cancel(active.handle, contextAvailable);
			__backend.dispose(contextAvailable);
			__backend = null;
		}
		if (active != null) jobs.unshift(active);
		for (job in jobs)
		{
			var promise = job.promise;
			job.release();
			promise.error(reason);
		}
	}
	#end
}

#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
private class TextureUploadJob
{
	public var source:BitmapData;
	public var image:Image;
	public var buffer:ImageBuffer;
	public var pixels:UInt8Array;
	public var bufferWidth:Int;
	public var bufferHeight:Int;
	public var version:Int;
	public var width:Int;
	public var height:Int;
	public var offsetX:Int;
	public var offsetY:Int;
	public var format:lime.graphics.PixelFormat;
	public var premultiplied:Bool;
	public var transparent:Bool;
	public var promise:Promise<BitmapData>;
	public var handle:TextureUploadHandle;

	public function new(source:BitmapData, promise:Promise<BitmapData>)
	{
		this.source = source;
		image = source.image;
		buffer = image.buffer;
		pixels = buffer.data;
		bufferWidth = buffer.width;
		bufferHeight = buffer.height;
		version = image.version;
		width = source.width;
		height = source.height;
		offsetX = image.offsetX;
		offsetY = image.offsetY;
		format = image.format;
		premultiplied = image.premultiplied;
		transparent = image.transparent;
		this.promise = promise;
	}

	public function release():Void
	{
		source = null;
		image = null;
		buffer = null;
		pixels = null;
		promise = null;
		handle = null;
	}
}
#end
#end
