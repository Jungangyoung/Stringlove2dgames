function love.load()
    mouse = {}
    cursor = love.mouse.newCursor("cursor.png", 0, 0)
    love.mouse.setCursor(cursor) 

    circle = {}
    circle.x, circle.y = 200, 300
    circle.r = 25
    --circle.speed = 150
    circle.mode = "line"

end

function love.update(dt)
    mouse.x, mouse.y = love.mouse.getPosition()
    if mouse.pressed == true then
        local dx = mouse.x - circle.x
        local dy = mouse.y - circle.y

        local dist = math.sqrt(dx * dx + dy * dy)

        if dist <= circle.r + 15 then
            circle.mode = "fill"
            circle.x = mouse.x
            circle.y = mouse.y
        end
    end
end

function love.draw()
    love.graphics.clear()
    love.graphics.setColor(1, 1, 1)
    love.graphics.print("Mouse Coordinates: " .. mouse.x .. ", " .. mouse.y)
    love.graphics.setColor(1, 1, 0)                     
    love.graphics.circle(circle.mode, circle.x, circle.y, circle.r)
    --love.graphics.line(mouse.x, mouse.y, circle.x, circle.y)
end

function love.mousepressed(x, y, button)
    if button == 1 then
        mouse.pressed = true
    end
end

function love.mousereleased(x, y, button)
    if button == 1 then
        mouse.pressed = false
        circle.mode = "line"
    end
end

function love.keypressed(key)

end

function love.keyreleased(key)

end