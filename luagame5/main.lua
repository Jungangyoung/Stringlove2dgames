function love.load()
    mouse = {}
    cursor = love.mouse.newCursor("cursor.png", 0, 0)
    love.mouse.setCursor(cursor) 

    circle = {}
    circle.x, circle.y = 200, 300
    circle.r = 25
    circle.speed = 100
end

function love.update(dt)
    mouse.x, mouse.y = love.mouse.getPosition()
    -- If the circle is to the left of the mouse:
    if circle.x < mouse.x then
	circle.x = circle.x + (circle.speed * 2.5 * dt)
    end
    
    -- If the circle is to the right of the mouse:
    if circle.x > mouse.x then
	circle.x = circle.x - (circle.speed * 2.5 * dt)
    end

    -- If the circle is above the mouse:
    if circle.y < mouse.y then
	circle.y = circle.y + (circle.speed * 2.5 * dt)
    end

    -- If the circle is below the mouse:
    if circle.y > mouse.y then
	circle.y = circle.y - (circle.speed * 2.5 * dt)
    end
end

function love.draw()
    love.graphics.clear()
    love.graphics.setColor(1, 1, 1)
    love.graphics.print("Mouse Coordinates: " .. mouse.x .. ", " .. mouse.y)
    love.graphics.setColor(1, 1, 0)                     
    love.graphics.circle("line", circle.x, circle.y, circle.r)
end

function love.mousepressed(x, y, button)
    if button == 1 then
        local dx = mouse.x - circle.x
        local dy = mouse.y - circle.y

        local dist = math.sqrt(dx * dx + dy * dy)

        if dist <= circle.r then
            circle.mode = "fill"
        end
    end
end

function love.mousereleased(x, y, button)
    if button == 1 then
        circle.mode = "line"
    end
end

function love.keypressed(key)

end

function love.keyreleased(key)

end
